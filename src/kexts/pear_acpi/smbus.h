// SPDX-License-Identifier: MIT
#pragma once

#include "ec.h"

namespace pear_acpi {

// ACPI 6.4 §12.9, EC-SMB-HC. SendByte uses command, not data[0].
enum class SmbusProtocol : uint8_t {
	WriteQuick = 2, ReadQuick, SendByte, ReceiveByte, WriteByte, ReadByte,
	WriteWord, ReadWord, WriteBlock, ReadBlock, ProcessCall, BlockProcessCall
};

// Word payloads are low byte first. Length always counts data bytes only.
struct SmbusData {
	unsigned length;
	uint8_t bytes[32];
};

struct SmbusReply {
	uint8_t status; // Raw SMB_STS: low five bits carry the host error code.
	SmbusData data;
};

struct SmbusAlarm {
	bool pending;
	uint8_t address;
	uint16_t value;
};

template<class Ports>
class SmbusHost {
	using EC = EmbeddedController<Ports>;
	using P = SmbusProtocol;
	using R = EcResult;
	enum : unsigned {
		protocol = 0, status = 1, address = 2, command = 3, data = 4,
		count = 36, alarmAddress = 37, alarmLow = 38, alarmHigh = 39
	};
	EC &ec;
	const unsigned base, polls;

	R read(unsigned reg, uint8_t &value) {
		return ec.transact(EC::readCommand, base + reg, value);
	}
	R write(unsigned reg, uint8_t value) {
		return ec.transact(EC::writeCommand, base + reg, value);
	}
	R idle(const typename EC::Guard &guard) {
		if (base > 255 - alarmHigh || !polls) return R::Invalid;
		auto result = ec.begin(guard);
		if (result != R::Ok) return result;
		uint8_t active;
		result = read(protocol, active);
		if (result != R::Ok) return result;
		return active ? R::Busy : R::Ok;
	}

public:
	// base is the EC register offset. As for raw EC calls, the caller
	// holds the firmware Global Lock when required by _GLK.
	SmbusHost(EC &controller, unsigned offset, unsigned completionPolls)
	    : ec(controller), base(offset), polls(completionPolls) {}

	R transfer(P op, unsigned slave, uint8_t cmd, bool pec,
	    const SmbusData &tx, SmbusReply &reply) {
		if (slave > 127 || (pec && op < P::SendByte)) return R::Invalid;
		unsigned send = 0, receive = 0;
		switch (op) {
		case P::WriteQuick: case P::ReadQuick: case P::SendByte: break;
		case P::ReceiveByte: case P::ReadByte: receive = 1; break;
		case P::WriteByte: send = 1; break;
		case P::WriteWord: send = 2; break;
		case P::ReadWord: receive = 2; break;
		case P::ProcessCall: send = receive = 2; break;
		case P::WriteBlock: case P::BlockProcessCall:
			if (!tx.length || tx.length > (op == P::WriteBlock ? 32u : 31u))
				return R::Invalid;
			send = tx.length;
			break;
		case P::ReadBlock: break;
		default: return R::Invalid;
		}
		if (tx.length != send) return R::Invalid;

		typename EC::Guard guard(ec.owned);
		auto result = idle(guard);
		if (result != R::Ok) return result;
		result = write(address, slave << 1);
		if (result == R::Ok && (op == P::SendByte || op >= P::WriteByte))
			result = write(command, cmd);
		for (unsigned i = 0; i < send && result == R::Ok; ++i)
			result = write(data + i, tx.bytes[i]);
		if (result == R::Ok && (op == P::WriteBlock || op == P::BlockProcessCall))
			result = write(count, send);
		if (result != R::Ok) return result;

		// Launch last. A timeout does not imply the device ignored a write;
		// never replay it. The next caller checks PRTCL before staging data.
		result = write(protocol, static_cast<uint8_t>(op) | (pec ? 0x80 : 0));
		if (result != R::Ok) return result;
		for (unsigned left = polls; ; --left) {
			uint8_t active;
			result = read(protocol, active);
			if (result != R::Ok) return result;
			if (!active) break;
			if (left == 1) return R::Timeout;
			ec.io.pause();
		}

		// Publish a complete reply only, or just status on HostError.
		SmbusReply out = {};
		result = read(status, out.status);
		if (result != R::Ok) return result;
		if (out.status & 0x1f) {
			reply = out;
			return R::HostError;
		}
		if (!(out.status & 0x80)) return R::InvalidReply;
		if (op == P::ReadBlock || op == P::BlockProcessCall) {
			uint8_t n;
			result = read(count, n);
			if (result != R::Ok) return result;
			if (!n || n + send > 32) return R::InvalidReply;
			receive = n;
		}
		for (unsigned i = 0; i < receive; ++i) {
			result = read(data + i, out.data.bytes[i]);
			if (result != R::Ok) return result;
		}
		out.data.length = receive;
		reply = out;
		return R::Ok;
	}

	// Call from deferred query handling. Only acknowledge ALRM after
	// capturing all three latched bytes; ordinary transfers preserve it.
	R takeAlarm(SmbusAlarm &alarm) {
		typename EC::Guard guard(ec.owned);
		auto result = idle(guard);
		if (result != R::Ok) return result;
		uint8_t flags, source, low, high;
		result = read(status, flags);
		if (result != R::Ok) return result;
		if (!(flags & 0x40)) {
			alarm = {};
			return R::Ok;
		}
		result = read(alarmAddress, source);
		if (result == R::Ok) result = read(alarmLow, low);
		if (result == R::Ok) result = read(alarmHigh, high);
		if (result == R::Ok) result = write(status, 0);
		if (result != R::Ok) return result;
		alarm = {true, static_cast<uint8_t>(source >> 1),
		    static_cast<uint16_t>(low | (high << 8))};
		return R::Ok;
	}
};

} // namespace pear_acpi

// SPDX-License-Identifier: MIT
#pragma once

#include <stdint.h>

namespace pear_acpi {

enum class EcResult {
	Ok, Busy, Invalid, Timeout, UnexpectedOutput, Offline, More,
	HostError, InvalidReply
};

template<class Ports> class SmbusHost;

// One instance per exclusively owned EC, with validated SystemIO resources
// from ECDT/_CRS. Shared firmware interfaces also require the ACPI Global
// Lock around each call. Run on a worker, never in the SCI interrupt filter.
template<class Ports>
class EmbeddedController {
	// A complete SMBus register sequence must share this EC's guard.
	friend class SmbusHost<Ports>;
	static constexpr uint8_t obf = 1, ibf = 2, sciEvent = 0x20;
	static constexpr uint8_t readCommand = 0x80, writeCommand = 0x81, queryCommand = 0x84;
	Ports &io;
	const uint16_t data, command;
	const unsigned polls;
	bool owned = false;
	bool offline = false;

	// Contention is retryable; never spin behind a preempted worker.
	struct Guard {
		bool &flag;
		const bool acquired;
		explicit Guard(bool &lock) : flag(lock),
		    acquired(!__atomic_test_and_set(&flag, __ATOMIC_ACQUIRE)) {}
		~Guard() {
			if (acquired) __atomic_clear(&flag, __ATOMIC_RELEASE);
		}
	};

	EcResult begin(const Guard &guard) const {
		if (!guard.acquired) return EcResult::Busy;
		if (!data || !command || data == command || !polls) return EcResult::Invalid;
		return offline ? EcResult::Offline : EcResult::Ok;
	}

	// One status-read budget across all phases of a command. Never discard
	// an unrelated byte, or mistake a late reply for the next transaction.
	EcResult wait(unsigned &left, bool reply, uint8_t &status) {
		while (left) {
			--left;
			status = io.read(command);
			if (!reply && (status & obf)) return EcResult::UnexpectedOutput;
			if (!(status & ibf) && (!reply || (status & obf))) return EcResult::Ok;
			if (left) io.pause();
		}
		return EcResult::Timeout;
	}

	EcResult transact(uint8_t op, uint8_t address, uint8_t &value) {
		unsigned left = polls;
		uint8_t status;
		auto result = wait(left, false, status);
		if (result != EcResult::Ok) return result;
		if (op == queryCommand && !(status & sciEvent)) {
			value = 0;
			return EcResult::Ok;
		}

		io.write(command, op);
		if (op != queryCommand) {
			result = wait(left, false, status);
			if (result == EcResult::Ok) io.write(data, address);
		}
		if (result == EcResult::Ok && op == writeCommand) {
			result = wait(left, false, status);
			if (result == EcResult::Ok) io.write(data, value);
		}
		if (result == EcResult::Ok) result = wait(left, op != writeCommand, status);
		if (result != EcResult::Ok) {
			// After a partial command only platform recovery/reset can
			// establish a fresh command boundary. Recreate the EC then.
			offline = true;
			return result;
		}
		if (op != writeCommand) value = io.read(data);
		return EcResult::Ok;
	}

public:
	EmbeddedController(Ports &ports, uint16_t dataPort, uint16_t commandPort,
	    unsigned pollBudget) : io(ports), data(dataPort), command(commandPort),
	    polls(pollBudget) {}
	EmbeddedController(const EmbeddedController &) = delete;
	EmbeddedController &operator=(const EmbeddedController &) = delete;

	EcResult read(uint8_t address, uint8_t &value) {
		Guard guard(owned);
		auto result = begin(guard);
		return result == EcResult::Ok ? transact(readCommand, address, value) : result;
	}

	EcResult write(uint8_t address, uint8_t value) {
		Guard guard(owned);
		auto result = begin(guard);
		return result == EcResult::Ok ? transact(writeCommand, address, value) : result;
	}

	// Dispatch count nonzero _Qxx codes after returning (even on a later
	// error): AML may access this EC recursively. More requests another
	// worker pass rather than monopolizing the shared SCI worker.
	EcResult queries(uint8_t *codes, unsigned capacity, unsigned &count) {
		count = 0;
		if (!codes || !capacity) return EcResult::Invalid;
		Guard guard(owned);
		auto result = begin(guard);
		if (result != EcResult::Ok) return result;
		while (count < capacity) {
			uint8_t code;
			result = transact(queryCommand, 0, code);
			if (result != EcResult::Ok || !code) return result;
			codes[count++] = code;
		}
		return EcResult::More;
	}
};

} // namespace pear_acpi

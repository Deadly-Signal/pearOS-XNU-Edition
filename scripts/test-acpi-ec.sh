#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

"${CXX:-c++}" -std=c++14 -Wall -Wextra -Werror -I"$root/src/kexts/pear_acpi" \
    -x c++ -o "$work/test" - <<'CPP'
#include "smbus.h"
#include <cassert>
#include <deque>
#include <functional>

using namespace pear_acpi;
using R = EcResult;
constexpr uint16_t D = 0x162, C = 0x166;

// Script every bus cycle, including repeated polling and the final IBF
// handshake. Unexpected reads are failures, even if no writes follow.
struct Mock {
	struct Cycle { char direction; uint16_t port; uint8_t value; };
	std::deque<Cycle> cycles;
	std::function<void()> onPause;
	unsigned pauses = 0;
	~Mock() { assert(cycles.empty()); }
	uint8_t next(char direction, uint16_t port) {
		assert(!cycles.empty());
		auto cycle = cycles.front();
		cycles.pop_front();
		assert(cycle.direction == direction && cycle.port == port);
		return cycle.value;
	}
	uint8_t read(uint16_t port) { return next('r', port); }
	void write(uint16_t port, uint8_t value) { assert(next('w', port) == value); }
	void pause() {
		++pauses;
		if (onPause) onPause();
	}
	void query(uint8_t code) {
		cycles.insert(cycles.end(), {{'r',C,32}, {'w',C,0x84}, {'r',C,1}, {'r',D,code}});
	}
	// Expand register expectations to actual EC port traffic at base 0xd8
	// (last legal base, so the final alarm byte is at 0xff).
	void rd(unsigned offset, uint8_t value) {
		cycles.insert(cycles.end(), {{'r',C,0}, {'w',C,0x80}, {'r',C,0},
		    {'w',D,uint8_t(0xd8+offset)}, {'r',C,1}, {'r',D,value}});
	}
	void wr(unsigned offset, uint8_t value) {
		cycles.insert(cycles.end(), {{'r',C,0}, {'w',C,0x81}, {'r',C,0},
		    {'w',D,uint8_t(0xd8+offset)}, {'r',C,0}, {'w',D,value}, {'r',C,0}});
	}
};

void testSmbus() {
	using P = SmbusProtocol;
	Mock io;
	EmbeddedController<Mock> ec(io,D,C,4);
	SmbusHost<Mock> bus(ec,0xd8,2);
	SmbusReply reply = {};
	SmbusAlarm alarm = {};
	SmbusData tx = {};
	for (unsigned i=0; i<32; ++i) tx.bytes[i] = i+1;
	auto run = [&](P op, bool pec=false) {
		return bus.transfer(op,0x0b,0xaa,pec,tx,reply);
	};
	assert(SmbusHost<Mock>(ec,0xd9,2).takeAlarm(alarm) == R::Invalid);
	assert(bus.transfer(P::ReadByte,128,0,false,tx,reply) == R::Invalid);
	assert(run(P::ReadQuick,true) == R::Invalid);
	assert(run(P::WriteBlock) == R::Invalid);
	assert(run(P::ProcessCall) == R::Invalid);
	assert(run(P(14)) == R::Invalid);
	tx.length = 32;
	assert(run(P::BlockProcessCall) == R::Invalid);
	tx.length = 33;
	assert(run(P::WriteBlock) == R::Invalid);

	struct Case { P op; uint8_t wire; bool cmd; unsigned sent, received; };
	const Case cases[] = {
		{P::WriteQuick,2,false,0,0}, {P::ReadQuick,3,false,0,0},
		{P::SendByte,0x84,true,0,0}, {P::ReceiveByte,5,false,0,1},
		{P::WriteByte,6,true,1,0}, {P::ReadByte,7,true,0,1},
		{P::WriteWord,8,true,2,0}, {P::ReadWord,0x89,true,0,2},
		{P::WriteBlock,10,true,32,0}, {P::ReadBlock,11,true,0,32},
		{P::ProcessCall,12,true,2,2}, {P::BlockProcessCall,0x8d,true,31,1}
	};
	io.onPause = [&] {
		assert(ec.write(0xd8,0) == R::Busy);
		assert(bus.takeAlarm(alarm) == R::Busy);
	};
	for (auto c : cases) {
		tx.length = c.sent;
		io.rd(0,0);
		io.wr(2,0x16);
		if (c.cmd) io.wr(3,0xaa);
		for (unsigned i=0; i<c.sent; ++i) io.wr(4+i,i+1);
		if (c.sent > 2) io.wr(36,c.sent);
		io.wr(0,c.wire);
		io.rd(0,c.wire);
		io.rd(0,0);
		io.rd(1,0xc0);
		if (c.op == P::ReadBlock || c.op == P::BlockProcessCall) io.rd(36,c.received);
		for (unsigned i=0; i<c.received; ++i) io.rd(4+i,0xf0-i);
		assert(run(c.op,c.wire & 128) == R::Ok);
		assert(reply.status == 0xc0 && reply.data.length == c.received);
		for (unsigned i=0; i<c.received; ++i) assert(reply.data.bytes[i] == 0xf0-i);
	}
	assert(io.pauses == 12);
	io.rd(0,0); io.rd(1,0xc0);
	io.rd(37,0x16); io.rd(38,0x34); io.rd(39,0x12); io.wr(1,0);
	assert(bus.takeAlarm(alarm) == R::Ok && alarm.pending);
	assert(alarm.address == 11 && alarm.value == 0x1234);
	io.rd(0,0); io.rd(1,0);
	assert(bus.takeAlarm(alarm) == R::Ok && !alarm.pending);

	tx.length = 0;
	auto receive = [&] { io.rd(0,0); io.wr(2,0x16); io.wr(0,5); };
	receive(); io.rd(0,5); io.rd(0,5);
	assert(run(P::ReceiveByte) == R::Timeout);
	io.rd(0,5);
	assert(run(P::ReceiveByte) == R::Busy);
	receive(); io.rd(0,0); io.rd(1,0x1f);
	assert(run(P::ReceiveByte) == R::HostError && reply.status == 0x1f);
	receive(); io.rd(0,0); io.rd(1,0);
	assert(run(P::ReceiveByte) == R::InvalidReply);
	for (unsigned n : {0,33}) {
		io.rd(0,0); io.wr(2,0x16); io.wr(3,0xaa); io.wr(0,11);
		io.rd(0,0); io.rd(1,128); io.rd(36,n);
		assert(run(P::ReadBlock) == R::InvalidReply);
	}
	tx.length = 1;
	io.rd(0,0); io.wr(2,0x16); io.wr(3,0xaa); io.wr(4,1); io.wr(36,1);
	io.wr(0,13); io.rd(0,0); io.rd(1,128); io.rd(36,32);
	assert(run(P::BlockProcessCall) == R::InvalidReply);
	// Transport failure after staging begins must not launch the request.
	io.rd(0,0); io.wr(2,0x16); io.cycles.push_back({'r',C,1});
	assert(run(P::WriteByte) == R::UnexpectedOutput);
}

int main() {
	testSmbus();
	Mock io;
	using EC = EmbeddedController<Mock>;
	EC ec(io,D,C,6);
	uint8_t value = 5, codes[2] = {};
	unsigned count = 99;
	assert(EC(io,D,D,6).read(0,value) == R::Invalid);
	assert(EC(io,0,C,6).write(0,0) == R::Invalid);
	assert(ec.queries(nullptr,2,count) == R::Invalid && !count);
	assert(ec.queries(codes,0,count) == R::Invalid);

	io.cycles = {{'r',C,2}, {'r',C,0}, {'w',C,0x80}, {'r',C,2}, {'r',C,0},
	             {'w',D,0xff}, {'r',C,0}, {'r',C,1}, {'r',D,0xab}};
	// Force contention mid-command deterministically, without timing races.
	io.onPause = [&] {
		assert(ec.write(1,2) == R::Busy);
		assert(ec.read(0,value) == R::Busy && value == 5);
		assert(ec.queries(codes,2,count) == R::Busy && !count);
	};
	assert(ec.read(0xff,value) == R::Ok && value == 0xab && io.pauses == 3);
	io.onPause = {};
	io.cycles.insert(io.cycles.end(), {{'r',C,0}, {'w',C,0x81}, {'r',C,0},
	    {'w',D,0}, {'r',C,0}, {'w',D,0xfe}, {'r',C,2}, {'r',C,0}});
	assert(ec.write(0,0xfe) == R::Ok);

	io.query(0x12);
	io.query(0xff);
	io.query(0);
	assert(ec.queries(codes,2,count) == R::More && count == 2);
	assert(codes[0] == 0x12 && codes[1] == 0xff);
	assert(ec.queries(codes,2,count) == R::Ok && !count);
	io.cycles.push_back({'r',C,0x40}); // SMI_EVT is not SCI_EVT
	assert(ec.queries(codes,2,count) == R::Ok && !count);

	io.cycles.insert(io.cycles.end(),6,{'r',C,2});
	assert(ec.read(1,value) == R::Timeout && value == 0xab);
	io.cycles.push_back({'r',C,1});
	assert(ec.write(1,2) == R::UnexpectedOutput);
	io.query(0x42);
	io.cycles.insert(io.cycles.end(),{{'r',C,32}, {'w',C,0x84}});
	io.cycles.insert(io.cycles.end(),5,{'r',C,0});
	assert(ec.queries(codes,2,count) == R::Timeout && count == 1 && codes[0] == 0x42);
	assert(ec.read(2,value) == R::Offline && value == 0xab);
	assert(io.cycles.empty());
}
CPP
"$work/test"
echo "ACPI EC and SMBus transaction tests passed"

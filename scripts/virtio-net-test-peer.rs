// SPDX-License-Identifier: MIT
//
// Tiny Ethernet peer for the QEMU VirtIO-net smoke test. It waits for a valid
// ARP or UDP packet over QEMU's framed socket backend. The guest must resolve
// our address, then exchange distinct datagrams through its BSD socket stack.
use std::env;
use std::fs;
use std::io::{self, Read, Write};
use std::net::TcpListener;

const DHCP_SIZE: usize = 300;

fn checksum(bytes: &[u8]) -> u16 {
    let mut sum = 0u32;
    for pair in bytes.chunks_exact(2) {
        sum += u16::from_be_bytes([pair[0], pair[1]]) as u32;
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn dhcp_discover(frame: &[u8]) -> Option<([u8; 6], [u8; DHCP_SIZE])> {
    if frame.len() < 14 + 20 + 8 + DHCP_SIZE
        || frame[12..14] != [0x08, 0x00]
        || frame[14] >> 4 != 4
        || frame[23] != 17
        || frame[34..38] != [0, 68, 0, 67]
    {
        return None;
    }
    let bootp_start = 14 + ((frame[14] & 0x0f) as usize) * 4 + 8;
    let bootp = frame.get(bootp_start..bootp_start + DHCP_SIZE)?;
    if bootp[0] != 1 || bootp[236..240] != [0x63, 0x82, 0x53, 0x63] {
        return None;
    }
    let mut mac = [0u8; 6];
    mac.copy_from_slice(&bootp[28..34]);
    let mut request = [0u8; DHCP_SIZE];
    request.copy_from_slice(bootp);
    Some((mac, request))
}

fn dhcp_offer(mac: [u8; 6], request: &[u8; DHCP_SIZE]) -> Vec<u8> {
    let mut frame = vec![0u8; 14 + 20 + 8 + DHCP_SIZE];
    frame[..6].fill(0xff);
    frame[6..12].copy_from_slice(&[0x52, 0x55, 10, 0, 2, 2]);
    frame[12..14].copy_from_slice(&[0x08, 0x00]);

    let ip = &mut frame[14..34];
    ip[0] = 0x45;
    ip[2..4].copy_from_slice(&((20 + 8 + DHCP_SIZE) as u16).to_be_bytes());
    ip[4..6].copy_from_slice(&0x5052u16.to_be_bytes());
    ip[6] = 0x40;
    ip[8] = 64;
    ip[9] = 17;
    ip[12..16].copy_from_slice(&[10, 0, 2, 2]);
    ip[16..20].fill(0xff);
    let header_checksum = checksum(ip);
    ip[10..12].copy_from_slice(&header_checksum.to_be_bytes());

    let udp = &mut frame[34..42];
    udp[0..4].copy_from_slice(&[0, 67, 0, 68]);
    udp[4..6].copy_from_slice(&((8 + DHCP_SIZE) as u16).to_be_bytes());
    let bootp = &mut frame[42..];
    bootp[0] = 2;
    bootp[1] = request[1];
    bootp[2] = request[2];
    bootp[4..8].copy_from_slice(&request[4..8]);
    bootp[10..12].copy_from_slice(&[0x80, 0]);
    bootp[16..20].copy_from_slice(&[10, 0, 2, 15]);
    bootp[20..24].copy_from_slice(&[10, 0, 2, 2]);
    bootp[28..34].copy_from_slice(&mac);
    bootp[236..240].copy_from_slice(&[0x63, 0x82, 0x53, 0x63]);
    bootp[240..243].copy_from_slice(&[53, 1, 2]); // DHCPOFFER
    bootp[243..249].copy_from_slice(&[54, 4, 10, 0, 2, 2]);
    bootp[249..255].copy_from_slice(&[51, 4, 0, 1, 0x51, 0x80]);
    bootp[255..261].copy_from_slice(&[1, 4, 255, 255, 255, 0]);
    bootp[261..267].copy_from_slice(&[3, 4, 10, 0, 2, 2]);
    bootp[267] = 255;
    frame
}

fn reply(frame: &[u8]) -> Option<Vec<u8>> {
    const MAC: [u8; 6] = [0x52, 0x55, 10, 0, 2, 2];
    const IP: [u8; 4] = [10, 0, 2, 2];
    if frame.len() < 42 {
        return None;
    }
    if frame[12..22] == [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] && frame[38..42] == IP {
        let mut out = frame[..42].to_vec();
        out[..6].copy_from_slice(&frame[6..12]);
        out[6..12].copy_from_slice(&MAC);
        out[21] = 2;
        out[32..42].copy_from_slice(&frame[22..32]);
        out[22..28].copy_from_slice(&MAC);
        out[28..32].copy_from_slice(&IP);
        println!("peer: answered ARP");
        return Some(out);
    }
    if let Some((mac, request)) = dhcp_discover(frame) {
        return Some(dhcp_offer(mac, &request));
    }
    // Only echo the unfragmented IPv4 datagrams for our test endpoint.
    if frame[..6] != MAC || frame[12..15] != [8, 0, 0x45] || frame[23] != 17
        || frame[26..30] != [10, 0, 2, 15] || frame[30..34] != IP
        || frame[36..38] != 7777u16.to_be_bytes() || frame[38..40] != [0, 24]
        || frame[16..18] != [0, 44] || frame.len() < 58 || checksum(&frame[14..34]) != 0
        || frame[20] & 0x3f != 0 || frame[21] != 0
    {
        return None;
    }
    let mut out = frame[..58].to_vec();
    // Swapping both endpoints preserves the IPv4 and UDP checksum sums.
    for (a, b, n) in [(0, 6, 6), (26, 30, 4), (34, 36, 2)] {
        for i in 0..n {
            out.swap(a + i, b + i);
        }
    }
    println!("peer: UDP echo {}", frame[57]);
    Some(out)
}

fn run() -> io::Result<()> {
    // The port file lets the shell script start QEMU only after the listener is
    // bound, without guessing a free port or racing the connection.
    let port_file = env::args_os()
        .nth(1)
        .expect("usage: virtio-net-test-peer PORT-FILE");
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    fs::write(&port_file, listener.local_addr()?.port().to_string())?;
    let (mut stream, _) = listener.accept()?;
    loop {
        let mut length = [0u8; 4];
        stream.read_exact(&mut length)?;
        let length = u32::from_be_bytes(length) as usize;
        if !(14..=65536).contains(&length) {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid Ethernet frame length"));
        }
        let mut frame = vec![0u8; length];
        stream.read_exact(&mut frame)?;
        println!(
            "peer: frame len={length} first={:02x?}",
            &frame[..frame.len().min(16)]
        );
        if let Some(response) = reply(&frame) {
            stream.write_all(&(response.len() as u32).to_be_bytes())?;
            stream.write_all(&response)?;
            stream.flush()?;
        }
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("virtio-net-test-peer: {error}");
        std::process::exit(1);
    }
}

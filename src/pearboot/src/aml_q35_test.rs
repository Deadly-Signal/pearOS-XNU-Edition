// SPDX-License-Identifier: MIT
//! Run the Q35 fixture in pearOS AML against the halted QEMU chipset.
extern crate std;

use super::{FirmwareReads, ReadOnlyHandler, discover_routes, vec};
use ::acpi::aml::{AmlError, Interpreter, namespace::AmlName, object::Object,
    op_region::{OpRegion, RegionHandler, RegionSpace},
    pci_routing::{LinkIrqClaim, LinkReservation, LinkTransactionOutcome, PciRoutingTable, Pin,
        apply_reserved_link_plan, plan_links}};
use std::{env, fs, io::{BufRead, BufReader, Write}, os::{fd::FromRawFd, unix::net::UnixStream},
    string::String, sync::{Arc, Mutex}, time::Duration};

struct Chipset {
    socket: BufReader<UnixStream>,
    held: bool,
    reject_second: bool,
    published: Option<[u32; 2]>,
}

impl Chipset {
    fn request(&mut self, command: &str, irq: Option<&str>) -> u32 {
        writeln!(self.socket.get_mut(), "{command}").unwrap();
        let mut response = String::new();
        assert_ne!(self.socket.read_line(&mut response).unwrap(), 0);
        if let Some(expected) = irq {
            assert_eq!(response.trim_end(), expected);
            response.clear();
            assert_ne!(self.socket.read_line(&mut response).unwrap(), 0);
        }
        let response = response.trim_end();
        if response == "OK" { return 0; }
        let value = response.strip_prefix("OK 0x").unwrap_or_else(|| panic!("{command}: {response}"));
        u32::from_str_radix(value, 16).unwrap()
    }

    fn registers(&mut self) -> [u32; 2] {
        [self.request("readw 0xfed1f144", None), self.request("readw 0xfed1f146", None)]
    }

    fn delivery(&mut self, bar: u32, gsi: u32) {
        self.request(&std::format!("writel {:#x} 1", bar + 0x60), Some(&std::format!("IRQ raise {gsi}")));
        self.request(&std::format!("writel {:#x} 1", bar + 0x64), Some(&std::format!("IRQ lower {gsi}")));
    }

    fn mask_sources(&mut self, masked: bool) {
        // Both devices were configured by the harness with only memory
        // decode enabled. Keep that bit while changing INTx Disable.
        let command = if masked { 0x402 } else { 2 };
        for address in ["outl 0xcf8 0x8000e804", "outl 0xcf8 0x8000e004"] {
            self.request(address, None);
            self.request(&std::format!("outw 0xcfc {command:#x}"), None);
            assert_eq!(self.request("inw 0xcfc", None), command);
        }
    }
}

#[derive(Clone)]
struct Owner(Arc<Mutex<Chipset>>);

// Exercise pearBoot's actual route extraction with the same live chipset
// registers used by the transaction test, not only the generic AML parser.
impl FirmwareReads for Owner {
    fn memory(&self, address: usize, width: usize) -> Option<u64> {
        if width != 2 || !matches!(address, 0xfed1f144 | 0xfed1f146) { return None; }
        Some(self.0.lock().unwrap().request(&std::format!("readw {address:#x}"), None).into())
    }
    fn pci(&self, _: ::acpi::PciAddress, _: u16, _: usize) -> Option<u64> { None }
}

fn register(region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
    if region.parent_device_path.as_string() != "\\_SB_" || region.base != 0xfed1f144 ||
        region.length != 4 || width != 2 || !matches!(offset, 0 | 2) {
        return Err(AmlError::HostAccessDenied);
    }
    Ok(region.base + offset as u64)
}

impl RegionHandler for Owner {
    fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
        let address = register(region, offset, width)?;
        Ok(self.0.lock().unwrap().request(&std::format!("readw {address:#x}"), None).into())
    }

    fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError> {
        let address = register(region, offset, width)?;
        let mut chipset = self.0.lock().unwrap();
        if !chipset.held { return Err(AmlError::HostAccessDenied); }
        let old = chipset.request(&std::format!("readw {address:#x}"), None);
        // The owner grants only the three INTA selector bits. The other
        // pins in this shared register must never change through AML.
        if value > u64::from(u16::MAX) || (value as u32 ^ old) & !7 != 0 {
            return Err(AmlError::HostAccessDenied);
        }
        if chipset.reject_second && offset == 2 && value & 7 == 2 {
            // Simulate a chipset ignoring the second write. _SRS returns
            // normally; only subsequent readback reveals the failure.
            assert_eq!(chipset.registers(), [0x3211, 0x3210]);
            return Ok(());
        }
        chipset.request(&std::format!("writew {address:#x} {value:#x}"), None);
        if chipset.request(&std::format!("readw {address:#x}"), None) != value as u32 {
            return Err(AmlError::HostAccessDenied);
        }
        Ok(())
    }
}

impl LinkReservation for Owner {
    fn begin(&mut self, before: &[LinkIrqClaim], after: &[LinkIrqClaim]) -> Result<(), AmlError> {
        assert!(before.iter().map(|r| r.gsi).eq([16, 16]));
        assert!(after.iter().map(|r| r.gsi).eq([17, 18]));
        let mut chipset = self.0.lock().unwrap();
        assert!(!chipset.held && chipset.published.is_none());
        chipset.mask_sources(true);
        // Check the union of old and revised IOAPIC inputs for mask,
        // delivery-pending and remote-IRR state.
        for entry in [0x30, 0x32, 0x34] {
            chipset.request(&std::format!("writel 0xfec00000 {entry:#x}"), None);
            assert_eq!(chipset.request("readl 0xfec00010", None) & 0x15000, 0x10000);
        }
        for status in ["readl 0xf0000024", "readl 0xf0100024"] {
            assert_eq!(chipset.request(status, None), 0);
        }
        chipset.held = true;
        Ok(())
    }

    fn finish(&mut self, outcome: LinkTransactionOutcome) -> Result<(), AmlError> {
        let mut chipset = self.0.lock().unwrap();
        assert!(chipset.held && chipset.published.is_none());
        let expected = if chipset.reject_second { LinkTransactionOutcome::RolledBack }
            else { LinkTransactionOutcome::Committed };
        assert_eq!(outcome, expected);
        let registers = chipset.registers();
        if outcome == LinkTransactionOutcome::Committed {
            assert_eq!(registers, [0x3211, 0x3212]);
            chipset.published = Some([17, 18]);
        } else {
            assert_eq!(registers, [0x3210, 0x3210]);
        }
        chipset.mask_sources(false);
        chipset.held = false;
        Ok(())
    }
}

#[test]
#[ignore = "run with tests/qemu/q35-apic-routing.py --aml"]
fn q35_apic_link_batch() {
    let fd = env::var("PEAR_QTEST_FD").unwrap().parse().unwrap();
    // The Python harness passes a connected socket and suspends its own
    // access until this process exits. This process takes its copy once.
    let socket = unsafe { UnixStream::from_raw_fd(fd) };
    socket.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    socket.set_write_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut owner = Owner(Arc::new(Mutex::new(Chipset {
        socket: BufReader::new(socket), held: false, reject_second: true, published: None,
    })));
    {
        // Without an explicitly authorized register reader, route discovery
        // must fail closed rather than fabricating a GSI from zeroed MMIO.
        let denied = ReadOnlyHandler::new(None);
        let denied_vm = Interpreter::new_discovery(denied.clone(), 2);
        let dsdt = fs::read(env::var_os("PEAR_Q35_DSDT").unwrap()).unwrap();
        let ssdt = fs::read(env::var_os("PEAR_Q35_SSDT").unwrap()).unwrap();
        denied_vm.load_table(&dsdt[36..]).unwrap();
        denied_vm.load_table(&ssdt[36..]).unwrap();
        let root: AmlName = "\\_SB_.PCI0".parse().unwrap();
        let mut routes = [crate::acpi::PciIntxRoute::EMPTY; 2];
        assert!(discover_routes(&denied_vm, &denied, &[root.clone()],
            &[(root, 0, 0)], &mut routes).is_err());

        let handler = ReadOnlyHandler::new(Some(&owner));
        let discovery = Interpreter::new_discovery(handler.clone(), 2);
        let dsdt = fs::read(env::var_os("PEAR_Q35_DSDT").unwrap()).unwrap();
        let ssdt = fs::read(env::var_os("PEAR_Q35_SSDT").unwrap()).unwrap();
        discovery.load_table(&dsdt[36..]).unwrap();
        discovery.load_table(&ssdt[36..]).unwrap();
        let root: AmlName = "\\_SB_.PCI0".parse().unwrap();
        let mut routes = [crate::acpi::PciIntxRoute::EMPTY; 2];
        assert_eq!(discover_routes(&discovery, &handler, &[root.clone()],
            &[(root, 0, 0)], &mut routes), Ok(2));
        assert!(routes.iter().all(|route| route.gsi == 16));
        assert!(routes.iter().any(|route| route.device == 28));
        assert!(routes.iter().any(|route| route.device == 29));
    }
    let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
    let dsdt = fs::read(env::var_os("PEAR_Q35_DSDT").unwrap()).unwrap();
    vm.load_table(&dsdt[36..]).unwrap();
    let ssdt = fs::read(env::var_os("PEAR_Q35_SSDT").unwrap()).unwrap();
    vm.load_table(&ssdt[36..]).unwrap();
    vm.install_region_handler(RegionSpace::SystemMemory, owner.clone());
    let prt = || "\\_SB_.PCI0._PRT".parse().unwrap();
    let pic = PciRoutingTable::from_prt_path(prt(), &vm).unwrap();
    assert!(std::format!("{pic:?}").contains("LNK"));
    vm.evaluate("\\_PIC".parse().unwrap(), vec![Object::Integer(1).wrap()]).unwrap();
    let table = PciRoutingTable::from_prt_path(prt(), &vm).unwrap();
    let active = |vm: &Interpreter<_>| [29, 28].map(|slot| table.route(slot, 0, Pin::IntA, vm).unwrap().irq);
    assert_eq!(active(&vm), [16, 16]);
    let links: [AmlName; 2] = ["\\_SB_.AL29".parse().unwrap(), "\\_SB_.AL28".parse().unwrap()];
    let plan = plan_links(&vm, &links, &[], |irq| (irq.irq != 16).then_some(0)).unwrap();
    assert_eq!(apply_reserved_link_plan(&mut vm, &plan, &mut owner), Err(AmlError::PrtInvalidGsi));
    assert_eq!(active(&vm), [16, 16]);
    {
        let mut chipset = owner.0.lock().unwrap();
        assert_eq!(chipset.published, None);
        chipset.delivery(0xf0000000, 16);
        chipset.delivery(0xf0100000, 16);
        chipset.reject_second = false;
    }
    apply_reserved_link_plan(&mut vm, &plan, &mut owner).unwrap();
    assert_eq!(active(&vm), [17, 18]);
    let mut chipset = owner.0.lock().unwrap();
    assert_eq!(chipset.published, Some([17, 18]));
    chipset.delivery(0xf0000000, 17);
    chipset.delivery(0xf0100000, 18);
    std::println!("PASS: AML APIC _PRT, live batch rollback, readback, and EDU delivery on GSI 17/18");
}

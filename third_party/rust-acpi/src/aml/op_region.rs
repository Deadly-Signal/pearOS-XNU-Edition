use crate::aml::{AmlError, namespace::AmlName};

#[derive(Clone, Debug)]
pub struct OpRegion {
    pub space: RegionSpace,
    pub base: u64,
    pub length: u64,
    pub parent_device_path: AmlName,
}

/// Scalar operation-region backend. The original region identifies the
/// owning device; offset is relative to its base and width is in bytes.
/// Protocol/connection descriptors require a separate transaction interface.
pub trait RegionHandler: Send + Sync {
    /// Nonlinear SMBus command transaction; reply is the complete ACPI data
    /// buffer. No fallback to scalar access is permitted.
    fn smbus(&self, _region: &OpRegion, _command_offset: usize, _attribute: u8,
        _write: bool, _data: [u8; 34]) -> Result<[u8; 34], AmlError> {
        Err(AmlError::NoHandlerForRegionAccess(RegionSpace::SmBus))
    }
    fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError>;
    fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError>;
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub enum RegionSpace {
    SystemMemory,
    SystemIO,
    PciConfig,
    EmbeddedControl,
    SmBus,
    SystemCmos,
    PciBarTarget,
    Ipmi,
    GeneralPurposeIo,
    GenericSerialBus,
    Pcc,
    Oem(u8),
    /// Internal immutable DataTableRegion snapshot, not an AML address-space ID.
    DataTable(usize),
}

impl From<u8> for RegionSpace {
    fn from(value: u8) -> Self {
        match value {
            0 => RegionSpace::SystemMemory,
            1 => RegionSpace::SystemIO,
            2 => RegionSpace::PciConfig,
            3 => RegionSpace::EmbeddedControl,
            4 => RegionSpace::SmBus,
            5 => RegionSpace::SystemCmos,
            6 => RegionSpace::PciBarTarget,
            7 => RegionSpace::Ipmi,
            8 => RegionSpace::GeneralPurposeIo,
            9 => RegionSpace::GenericSerialBus,
            10 => RegionSpace::Pcc,
            _ => RegionSpace::Oem(value),
        }
    }
}

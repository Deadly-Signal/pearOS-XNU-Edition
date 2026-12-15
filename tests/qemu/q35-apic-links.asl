// SPDX-License-Identifier: MIT
// Dedicated interrupt test topology: two EDU devices at 00:1c.0/00:1d.0.
// The harness owns the ICH9 RCBA at 0xfed1c000. Do not load on real hardware.
DefinitionBlock ("", "SSDT", 2, "PEAR", "APICLINK", 1)
{
    External (\_SB.PCI0.PRTA, PkgObj)

    Scope (\_SB)
    {
        OperationRegion (DIRG, SystemMemory, 0xFED1F144, 4)
        Field (DIRG, WordAcc, NoLock, Preserve)
        {
            RA29, 3,
            , 13,
            RA28, 3
        }

        Method (RIRQ, 1, Serialized)
        {
            Name (RBUF, ResourceTemplate ()
            {
                Interrupt (ResourceConsumer, Level, ActiveHigh, Shared) {16}
            })
            CreateDWordField (RBUF, 5, RNUM)
            Store (Add (Arg0, 16), RNUM)
            Return (RBUF)
        }

        Device (AL28)
        {
            Name (_HID, EisaId ("PNP0C0F"))
            Name (_UID, 28)
            Name (_PRS, ResourceTemplate ()
            {
                Interrupt (ResourceConsumer, Level, ActiveHigh, Shared) {16, 18}
            })
            Method (_CRS, 0, Serialized) { Return (RIRQ (RA28)) }
            Method (_SRS, 1, Serialized)
            {
                CreateDWordField (Arg0, 5, RNUM)
                Name (IRQV, Zero)
                Store (RNUM, IRQV)
                If (LOr (LEqual (IRQV, 16), LEqual (IRQV, 18)))
                {
                    Store (Subtract (IRQV, 16), RA28)
                }
            }
        }

        Device (AL29)
        {
            Name (_HID, EisaId ("PNP0C0F"))
            Name (_UID, 29)
            Name (_PRS, ResourceTemplate ()
            {
                Interrupt (ResourceConsumer, Level, ActiveHigh, Shared) {16, 17}
            })
            Method (_CRS, 0, Serialized) { Return (RIRQ (RA29)) }
            Method (_SRS, 1, Serialized)
            {
                CreateDWordField (Arg0, 5, RNUM)
                Name (IRQV, Zero)
                Store (RNUM, IRQV)
                If (LOr (LEqual (IRQV, 16), LEqual (IRQV, 17)))
                {
                    Store (Subtract (IRQV, 16), RA29)
                }
            }
        }
    }

    // QEMU's _PIC(1) makes the original _PRT return PRTA.
    // Replace the APIC package only; leave the PIC table and method intact.
    CopyObject (Package ()
    {
        Package () {0x001CFFFF, Zero, "\\_SB_.AL28", Zero},
        Package () {0x001DFFFF, Zero, "\\_SB_.AL29", Zero}
    }, \_SB.PCI0.PRTA)
}

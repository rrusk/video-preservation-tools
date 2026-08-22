# FireWire DV Capture Host Configurations

This records the FireWire configurations used to capture the archive. Most of
the existing DV files were captured on the late-2012 Mac Mini, so its unusual
LSI-controller workaround is historically important even though current
captures are normally made on the current workstation with a Texas Instruments
controller.

## Shared capture equipment

- Sony DCR-TRV330 connected at S100 over FireWire/i.LINK.
- A 9-pin 1394b to 4-pin 1394a cable connects the host controller to the
  camcorder.
- `dvgrab` receives the DV stream without video or audio re-encoding.

For a Digital8 recording, this transfers the DV data already recorded on the
tape. For an internally played Hi8/Video8 tape or an external analog input, the
camcorder first converts the analog signal to DV; FireWire then transfers that
new DV stream without another encode.

## Current capture workstation

The current capture host runs Ubuntu 22.04 LTS and uses:

```text
Texas Instruments XIO2213A/B/XIO2221 IEEE-1394b OHCI Controller
PCI ID: 104c:823f
Driver: firewire_ohci
```

This controller works with the standard `firewire_ohci` configuration. It does
not require a `quirks` override in the kernel command line or a custom
`modprobe.d` setting.

Verify the controller and driver with:

```bash
lspci -nn | grep -i -E 'firewire|1394'
lsmod | grep '^firewire_'
```

With the camcorder connected and powered on, verify that its FireWire device
appears and review recent kernel messages:

```bash
ls -l /dev/fw*
sudo dmesg | grep -i firewire
```

## Historical capture host: late-2012 Mac Mini

The Mac Mini booted Ubuntu 24.04 LTS from an external SSD and used:

```text
LSI Corporation FW643 [TrueFire] PCIe 1394b Controller
PCI ID: 11c1:5901
Driver: firewire_ohci
```

### Observed failure

Without an override, the controller was detected but the FireWire bus did not
enumerate the camcorder. No useful `/dev/fw*` devices appeared. The relevant
kernel output included:

```text
firewire_ohci 0000:03:00.0: added OHCI v1.10 device as card 0, quirks 0x0
firewire_ohci 0000:03:00.0: isochronous cycle inconsistent
```

### Configuration that worked

The Mac Mini was configured with `firewire_ohci.quirks=0x10` on the kernel
command line and the equivalent module option. In the Ubuntu kernel used here,
`0x10` means `disable MSI`. It should therefore be described as the MSI-disable
workaround that resolved this controller's enumeration failure, not as a
cycle-timer quirk.

In `/etc/default/grub`, the existing kernel arguments were extended with:

```text
firewire_ohci.quirks=0x10
```

For example:

```text
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash firewire_ohci.quirks=0x10"
```

The boot menu was regenerated with:

```bash
sudo update-grub
```

The same value was recorded in `/etc/modprobe.d/firewire.conf`:

```text
options firewire_ohci quirks=0x10
```

The module was also listed in `/etc/modules-load.d/firewire.conf`:

```text
firewire_ohci
```

After a cold boot, the working configuration reported `quirks 0x10` and
created controller and camcorder devices similar to:

```text
firewire_ohci 0000:03:00.0: added OHCI v1.10 device as card 0, quirks 0x10
firewire_core 0000:03:00.0: created device fw0: ... S800
firewire_core 0000:03:00.0: created device fw1: ... S100
```

This is a record of the configuration that worked on that particular Mac
Mini/LSI combination. It is not a general recommendation for other OHCI
controllers; check `modinfo firewire_ohci` on the installed kernel before
interpreting any numeric quirk value.

## Current capture procedure

Install the required capture utility with:

```bash
sudo apt install dvgrab
```

Use the maintained scripts rather than invoking the older Type-2 AVI examples:

```bash
# Digital8, Hi8, or Video8 tape played inside the DCR-TRV330
capture/digital8/capture_tape.sh [-t hi8|dv] TAPE_ID [DESCRIPTION]

# External VCR or other analog source passed through the DCR-TRV330
capture/digital8/capture_passthrough.sh SOURCE_ID [DESCRIPTION]
```

Both scripts currently request `dvgrab --format raw`, producing raw `.dv`
files. This replaced the earlier DV Type-1 and Type-2 AVI capture variants.
They also disable dvgrab's size-based splitting with `--size 0`, retain capture
logs, and report status needed to audit dropped or damaged frames.

`capture_tape.sh` uses AV/C transport control when it works and applies
tape-type-specific naming and splitting. `capture_passthrough.sh` uses
`--noavc` because an external VCR, not the camcorder transport, controls
playback.

Stop capture with `Ctrl+C` and allow the script to close the output and log
cleanly. Review the resulting capture with the appropriate quality-check tool
before trimming or processing it.

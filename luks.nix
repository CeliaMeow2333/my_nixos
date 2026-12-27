# Full-disk encryption (LUKS2 + YubiKey FIDO2) and random-key encrypted swap.
{ ... }:

{
  # Ensure USB HID and hardware AES drivers are available in initrd so
  # YubiKey 5C NFC (FIDO2) and NVMe AES-XTS decryption work cleanly at boot.
  boot.initrd.availableKernelModules = [
    "hid_generic"
    "usbhid"
    "aesni_intel"
  ];

  # Enable systemd FIDO2 token plugin and udev rules in stage 1 (initrd).
  boot.initrd.systemd.fido2.enable = true;

  # Encrypted root partition (/dev/nvme0n1p2, referenced by stable GPT PARTUUID).
  # Unlock order: YubiKey FIDO2 (PIN + touch) -> fallback to LUKS passphrase after 10s.
  boot.initrd.luks.devices."cryptroot" = {
    device = "/dev/disk/by-partuuid/67c06311-e303-40e1-96bd-d99698804e1d";
    allowDiscards = true;
    bypassWorkqueues = true;
    crypttabExtraOpts = [
      "fido2-device=auto"
      "token-timeout=10"
    ];
  };

  # Explicitly mount the EFI System Partition (/dev/nvme0n1p1) with restrictive permissions.
  fileSystems."/efi" = {
    device = "/dev/disk/by-uuid/9F64-3647";
    fsType = "vfat";
    options = [
      "fmask=0077"
      "dmask=0077"
    ];
  };

  # Encrypted ephemeral swap (/dev/nvme0n1p3, fresh random key on every boot).
  # Note: hibernation is not supported with randomEncryption.
  swapDevices = [
    {
      device = "/dev/disk/by-partuuid/6181d0f5-2b22-47f9-a432-bb1e4ef99e3b";
      randomEncryption = {
        enable = true;
        allowDiscards = true;
      };
    }
  ];
}

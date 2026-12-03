# Changelog

All notable changes to avocado-bsp-recomputer-mini-j501x are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed
- Ship `tegra234-dcb-p3701-0000-hdmi.dtbo`, which `CARRIER_FV_DCE_OVERLAY` already named. The
  feed publishes only the p3767 overlay, so the flash failed in `fdtoverlay` without it.
  `dtb/build-dtb.sh` builds it from Seeed's source and checks that it applies to the DTB.
- Keep UEFI from resetting the camera device tree. The BSP's devkit dynamic overlay carries six
  unconditional `fragment-camera*` fragments that cut `tegra-capture-vi` and `nvcsi` to 2 channels
  on this carrier. A copy without them shadows the BSP's, and `CARRIER_FV_PLUGIN_MANAGER_OVERLAYS`
  drops the four devkit camera overlays. `dtb/stage-boot-overlays.sh` builds and verifies both.

## [0.1.0]

### Added
- Initial release in its own repository: carrier support for the Seeed reComputer Mini J5012
  on JetPack 7.2 (L4T R39.2.0), 2026 feed only.

### Changed
- Renamed from avocado-bsp-recomputer-mini-j5012-r39 (published at 0.1.0) to follow the
  other bsp-recomputer-* names. The files are unchanged.

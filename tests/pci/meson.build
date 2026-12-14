project('pci-segments', ['cpp', 'rust'], default_options: ['cpp_std=c++17', 'rust_std=2021', 'b_ndebug=false'])

firmware = executable('firmware', 'firmware.rs')
scanner = executable('scanner', 'scanner.cpp')
test('firmware-to-scanner', scanner, depends: firmware,
  args: [custom_target('handoff', output: 'handoff.bin', command: [firmware, '@OUTPUT@'], build_by_default: true)])

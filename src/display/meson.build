pearfb_client_inc = include_directories(
    '../include',
    '.',
)

# Host client tests use the project's IOKit ABI declarations and public HID
# contract, so the Meson userspace build does not require the XNU submodule.
pearfb_client_lib = static_library(
    'pearframebuffer-client',
    'pear_framebuffer_client.c',
    'pear_hid_client.c',
    include_directories: pearfb_client_inc,
    install: false,
)

pearfb_client_test = executable(
    'test-pearframebuffer-client',
    'tests/test_client.c',
    'pear_framebuffer_client.c',
    'pear_hid_client.c',
    include_directories: pearfb_client_inc,
)
test('pearframebuffer-client', pearfb_client_test)

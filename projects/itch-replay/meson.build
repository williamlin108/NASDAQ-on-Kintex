# Meson build for the itch-replay DPDK streamer, virtual exchange, and protocol tests.
project('itch-replay', 'c', 'cpp',
  version : '0.1',
  default_options : ['c_std=gnu17', 'cpp_std=c++20', 'buildtype=debugoptimized', 'warning_level=2'])

dpdk = dependency('libdpdk')

executable('itch-replay',
  ['src/main.c', 'src/itch_proto.c', 'src/dpdk_io.c'],
  dependencies : dpdk,
  c_args : ['-march=native'])

test_proto = executable('test-proto',
  ['tests/test_proto.c', 'src/itch_proto.c'],
  include_directories : include_directories('src'))
test('itch-proto', test_proto)

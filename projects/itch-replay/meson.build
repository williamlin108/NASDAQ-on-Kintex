# Meson build for itch-replay (DPDK ITCH streamer + simulated exchange), the itch-filter
# tool, and the unit tests. Without libdpdk only itch-filter and the tests are built.
project('itch-replay', 'c',
  version : '0.2',
  default_options : ['c_std=gnu17', 'buildtype=debugoptimized', 'warning_level=2'])

zlib = dependency('zlib')
dpdk = dependency('libdpdk', required : false)
inc = include_directories('src')

core = static_library('replay-core',
  ['src/wire.c', 'src/itch_file.c', 'src/exchange.c', 'src/replay.c', 'src/jsonl.c'],
  dependencies : zlib)

executable('itch-filter', 'tools/itch_filter.c',
  include_directories : inc, link_with : core, dependencies : zlib)

if dpdk.found()
  executable('itch-replay',
    ['src/main.c', 'src/dpdk_io.c', 'src/ctl.c'],
    link_with : core,
    dependencies : [dpdk, zlib],
    c_args : ['-march=native'])
endif

test_host = executable('test-host', 'tests/test_host.c',
  include_directories : inc, link_with : core, dependencies : zlib)
test('host', test_host)

# requires_mkdwarfs / requires_fuse: real mkdwarfs and real FUSE mounts
# (CI installs both and passes --include for them).
# requires_zpool: the :zfs release backend against a real ZFS pool, which
# needs root to create the pool -- deliberately opt-in, see
# test/abyssal/datasets/zfs_pool_test.exs.
ExUnit.start(exclude: [:requires_mkdwarfs, :requires_fuse, :requires_zpool])

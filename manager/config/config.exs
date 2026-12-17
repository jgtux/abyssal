import Config

# Which ReleaseStore backend builds a release under name/version: :dir
# (plain directory, the original behavior, needs nothing but a writable
# path) or :zfs (per-version ZFS datasets under release_zfs_dataset plus
# a snapshot per publish -- see Abyssal.Datasets.ReleaseStore). A bad
# value fails here, at boot, with the value in the message rather than as
# an unknown-backend surprise later.
release_backend =
  case System.get_env("ABYSSAL_RELEASE_BACKEND", "dir") do
    "dir" ->
      :dir

    "zfs" ->
      :zfs

    other ->
      raise "ABYSSAL_RELEASE_BACKEND must be \"dir\" or \"zfs\", got: #{inspect(other)}"
  end

config :abyssal,
  grpc_port: 50051,
  release_backend: release_backend,
  # Parent ZFS dataset for the :zfs backend, e.g. "tank/abyssal". Must
  # already exist and have a managed mountpoint (not "legacy"/"none"):
  # ReleaseStore.root/0 resolves to that mountpoint, and a plain
  # `zfs create` on a dataset with a managed mountpoint is what gives every
  # name/version its own directory tree underneath it.
  release_zfs_dataset: System.get_env("ABYSSAL_RELEASE_ZFS_DATASET"),
  zfs_bin: System.get_env("ABYSSAL_ZFS_BIN", "zfs"),
  release_root: System.get_env("ABYSSAL_RELEASE_ROOT", "data/releases"),
  # README's Mounted mode: every dataset is mounted at
  # <mount_root>/<name>/<version> via the dwarfs FUSE driver.
  mount_root: System.get_env("ABYSSAL_MOUNT_ROOT", "/mnt/abyssal"),
  # Decrypted images of mounted encrypted datasets live here, and only
  # while mounted. Default is RAM-backed tmpfs so plaintext never touches
  # persistent storage -- see Abyssal.Datasets.Mounts.
  decrypt_root: System.get_env("ABYSSAL_DECRYPT_ROOT", "/dev/shm/abyssal"),
  dwarfs_bin: System.get_env("ABYSSAL_DWARFS_BIN", "dwarfs"),
  fusermount_bin: System.get_env("ABYSSAL_FUSERMOUNT_BIN", "fusermount3")

# The application (and so Datasets.Mounts, whose init wipes decrypt_root
# and unmounts stale mounts under mount_root) boots for every `mix test`.
# Never let that touch a dev manager's real roots running alongside it;
# individual tests further isolate themselves via
# Abyssal.Test.IsolatedRoots.
if config_env() == :test do
  test_root = Path.join(System.tmp_dir!(), "abyssal_test_app")

  config :abyssal,
    # Pinned, not inherited: a developer running `mix test` with
    # ABYSSAL_RELEASE_BACKEND=zfs exported for their dev manager must not
    # silently turn the suite into one that writes real ZFS datasets.
    # The ZFS backend's own tests set this per test.
    release_backend: :dir,
    release_root: Path.join(test_root, "releases"),
    mount_root: Path.join(test_root, "mnt"),
    decrypt_root: Path.join(test_root, "shm")
end

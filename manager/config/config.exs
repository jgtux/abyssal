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

# Where the gRPC listener binds. Localhost by default: this API has no
# transport security and (unless ABYSSAL_AUTH_TOKEN is set) no authentication,
# so anyone who can reach the port can publish and can read any plaintext
# dataset. Export ABYSSAL_BIND_IP=0.0.0.0 (or a LAN address) to expose it on
# purpose.
bind_ip =
  case :inet.parse_address(String.to_charlist(System.get_env("ABYSSAL_BIND_IP", "127.0.0.1"))) do
    {:ok, ip} ->
      ip

    {:error, _} ->
      raise "ABYSSAL_BIND_IP must be an IP address, got: #{inspect(System.get_env("ABYSSAL_BIND_IP"))}"
  end

config :abyssal,
  grpc_port: 50051,
  bind_ip: bind_ip,
  # Shared-secret bearer token. Set, every RPC needs
  # `authorization: Bearer <token>` or is rejected unauthenticated. Unset =
  # no authentication (default, unchanged for loopback use). See
  # Abyssal.Grpc.AuthInterceptor for what this does and does not buy.
  auth_token: System.get_env("ABYSSAL_AUTH_TOKEN"),
  release_backend: release_backend,
  # Parent ZFS dataset for the :zfs backend, e.g. "tank/abyssal". Must
  # already exist and have a managed mountpoint (not "legacy"/"none"):
  # ReleaseStore.root/0 resolves to that mountpoint, and a plain
  # `zfs create` on a dataset with a managed mountpoint is what gives every
  # name/version its own directory tree underneath it.
  release_zfs_dataset: System.get_env("ABYSSAL_RELEASE_ZFS_DATASET"),
  # Identity key used by `publish --sign`: path to the private key file
  # `abyssal keygen` writes (its `.pub` sibling is read from the same
  # path + ".pub"). Nil = signing unavailable, which is the default.
  identity_key_path: System.get_env("ABYSSAL_IDENTITY_KEY"),
  # Passphrase for a passphrase-encrypted identity key file: either the value
  # itself or the path to a file holding it (the file is the better form --
  # /proc/<pid>/environ is readable by the same user and an env var also
  # leaks into crash dumps and children). Used only when the key file is
  # encrypted; see Abyssal.Crypto.Identity.
  identity_passphrase: System.get_env("ABYSSAL_IDENTITY_PASSPHRASE"),
  identity_passphrase_file: System.get_env("ABYSSAL_IDENTITY_PASSPHRASE_FILE"),
  # Directory of <key_id>.pub files a verify trusts; nil means
  # ~/.abyssal/trusted. See Abyssal.Crypto.TrustedKeys.
  trusted_keys_dir: System.get_env("ABYSSAL_TRUSTED_KEYS_DIR"),
  zfs_bin: System.get_env("ABYSSAL_ZFS_BIN", "zfs"),
  # Verify a dataset's archive_sha256 against the manifest before mounting
  # it -- README's "Integrity over convenience". On, this reads the whole
  # archive once per mount (per process boot, not per read: an already
  # mounted dataset is not re-checked). Off, the field is recorded and
  # returned at publish but nothing checks it -- only defensible when the
  # underlying storage does its own verification (a ZFS pool with scrubs).
  verify_on_mount: System.get_env("ABYSSAL_VERIFY_ON_MOUNT", "true") not in ["false", "0", "no"],
  # Upper bound on a single pread in Abyssal.Datasets.Reader. A corrupt
  # DwarFS block behind a FUSE mount does not return an error, it hangs
  # (observed: a dd through a mount of a bit-flipped image never returned),
  # so the read is given a deadline instead of pinning the gRPC handler.
  read_timeout_ms: String.to_integer(System.get_env("ABYSSAL_READ_TIMEOUT_MS", "10000")),
  # Signing policy: with this on, a dataset with no signature (or one from a
  # key the manager does not trust) cannot be published, mounted, or read.
  # Off by default -- most datasets are unsigned -- but for a store where
  # provenance matters it is the difference between "signing exists" and
  # "signing is enforced": without it, stripping a manifest's signature is an
  # undetected downgrade to a valid unsigned dataset.
  require_signature: System.get_env("ABYSSAL_REQUIRE_SIGNATURE", "false") in ["true", "1", "yes"],
  release_root: System.get_env("ABYSSAL_RELEASE_ROOT", "data/releases"),
  # README's Mounted mode: every dataset is mounted at
  # <mount_root>/<name>/<version> via the dwarfs FUSE driver.
  mount_root: System.get_env("ABYSSAL_MOUNT_ROOT", "/mnt/abyssal"),
  # Decrypted images of mounted encrypted datasets live here, and only
  # while mounted. Default is RAM-backed tmpfs so plaintext never touches
  # persistent storage -- see Abyssal.Datasets.Mounts.
  decrypt_root: System.get_env("ABYSSAL_DECRYPT_ROOT", "/dev/shm/abyssal"),
  dwarfs_bin: System.get_env("ABYSSAL_DWARFS_BIN", "dwarfs"),
  # dwarfsck ships in the same DwarFS release as mkdwarfs/dwarfs; it is what
  # checks the per-block checksums inside an image (--check-integrity).
  dwarfsck_bin: System.get_env("ABYSSAL_DWARFSCK_BIN", "dwarfsck"),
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
    # Same reasoning: a developer's real signing key must never end up in a
    # test publish. Tests that need one install a throwaway identity.
    identity_key_path: nil,
    identity_passphrase: nil,
    identity_passphrase_file: nil,
    trusted_keys_dir: nil,
    require_signature: false,
    auth_token: nil,
    bind_ip: {127, 0, 0, 1},
    release_root: Path.join(test_root, "releases"),
    mount_root: Path.join(test_root, "mnt"),
    decrypt_root: Path.join(test_root, "shm")
end

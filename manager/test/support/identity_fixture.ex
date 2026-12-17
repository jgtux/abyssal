defmodule Abyssal.Test.IdentityFixture do
  @moduledoc """
  A throwaway ML-DSA-65 identity in a per-test temp dir, wired into the
  manager's config: `:identity_key_path` (what `publish --sign` signs with)
  and `:trusted_keys_dir` (what a verify trusts). Both point at the *same*
  generated key, so sign-then-verify lines up out of the box.

  Everything the fixture sets is restored on exit; call it from a test that
  is `async: false`, since app env is global.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Abyssal.Crypto.Identity

  @spec install(keyword()) :: %{public: binary(), private: binary(), key_id: String.t()}
  def install(opts \\ []) do
    dir = Path.join(System.tmp_dir!(), "abyssal_identity_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    identity = Identity.generate()
    key_path = Path.join(dir, "id_ml-dsa-65")

    # passphrase: "..." writes an encrypted key file and configures the
    # passphrase the manager would unlock it with (via a file, the form the
    # README recommends over the env var).
    case Keyword.get(opts, :passphrase) do
      nil ->
        Identity.write_private(key_path, identity.private)

      passphrase ->
        Identity.write_private(key_path, identity.private, passphrase,
          iterations: Keyword.get(opts, :iterations, 1_000)
        )

        passphrase_path = Path.join(dir, "identity_passphrase")
        File.write!(passphrase_path, passphrase <> "\n")
        File.chmod!(passphrase_path, 0o600)
        put_env(:identity_passphrase_file, passphrase_path)
    end

    File.write!(key_path <> ".pub", Identity.encode(identity.public))

    trusted_dir = Path.join(dir, "trusted")
    File.mkdir_p!(trusted_dir)

    # trust: false leaves the key out of the trust set -- what a verifier that
    # was never told about this publisher sees.
    if Keyword.get(opts, :trust, true) do
      File.write!(
        Path.join(trusted_dir, identity.key_id <> ".pub"),
        Identity.encode(identity.public)
      )
    end

    put_env(:identity_key_path, key_path)
    put_env(:trusted_keys_dir, trusted_dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    identity
  end

  @doc "Puts an app env value and restores it (or its absence) on exit."
  def put_env(key, value) do
    previous = Application.fetch_env(:abyssal, key)
    Application.put_env(:abyssal, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:abyssal, key, old)
        :error -> Application.delete_env(:abyssal, key)
      end
    end)
  end
end

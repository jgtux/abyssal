defmodule Abyssal.Crypto.TrustedKeys do
  @moduledoc """
  The set of publisher identities a verifier will accept.

  A directory of `<key_id>.pub` files, each holding the base64 public key
  (the sibling `abyssal keygen` writes). Trusting a publisher means copying
  their `.pub` file in there -- out of band, on purpose: nothing inside a
  manifest or a signature can make a key trusted, or a dataset could
  vouch for itself.

  Default directory `~/.abyssal/trusted`, overridable with
  `ABYSSAL_TRUSTED_KEYS_DIR`. A missing directory is an empty trust set,
  not an error.
  """

  alias Abyssal.Crypto.Identity

  @spec dir() :: Path.t()
  def dir do
    case Application.get_env(:abyssal, :trusted_keys_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> Path.join(System.user_home!(), ".abyssal/trusted")
    end
  end

  @doc """
  Looks up a trusted public key by id.

  `<key_id>.pub` is the canonical filename, but any `*.pub` in the directory
  is accepted if its *content* hashes to the id -- trusting a publisher is
  dropping their `.pub` file in the directory, and it should not depend on
  having renamed it first. The match is by sha256 of the key, so a wrongly
  named file can only ever stand for the key it actually contains.

  `{:error, :unknown_key}` means "not in the trust set" (the caller reports
  the dataset as signed by an untrusted key); every other error means a
  trusted key file is there but unusable.
  """
  @spec fetch(String.t()) :: {:ok, Identity.public_key()} | {:error, term()}
  def fetch(key_id) when is_binary(key_id) do
    if valid_key_id?(key_id) do
      case read_public(Path.join(dir(), key_id <> ".pub")) do
        {:ok, public} ->
          if Identity.key_id(public) == key_id,
            do: {:ok, public},
            else: {:error, {:trusted_key_id_mismatch, key_id}}

        :absent ->
          scan(key_id)

        other ->
          other
      end
    else
      {:error, {:invalid_key_id, key_id}}
    end
  end

  defp scan(key_id) do
    dir()
    |> Path.join("*.pub")
    |> Path.wildcard()
    |> Enum.find_value({:error, :unknown_key}, fn path ->
      with {:ok, public} <- read_public(path),
           true <- Identity.key_id(public) == key_id do
        {:ok, public}
      else
        _ -> nil
      end
    end)
  end

  defp read_public(path) do
    with {:ok, text} <- File.read(path),
         {:ok, public} <- Identity.decode(text) do
      # A .pub holding the wrong number of bytes is a corrupt or wrong file,
      # not a key -- and :crypto raises rather than returning false on a
      # wrong-sized one.
      if byte_size(public) == Identity.public_key_bytes() do
        {:ok, public}
      else
        {:error, {:trusted_key_bad_size, path, byte_size(public)}}
      end
    else
      {:error, :enoent} -> :absent
      :error -> {:error, {:trusted_key_unreadable, path}}
      {:error, _} = error -> error
    end
  end

  @spec trusted?(String.t()) :: boolean()
  def trusted?(key_id), do: match?({:ok, _}, fetch(key_id))

  # A key id becomes a filename, and a manifest is attacker-controlled input
  # to fetch/1 -- anything but 64 lowercase hex characters is refused rather
  # than joined into a path.
  defp valid_key_id?(key_id), do: Regex.match?(~r/\A[0-9a-f]{64}\z/, key_id)
end

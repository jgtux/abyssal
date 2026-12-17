defmodule Abyssal.Crypto.Identity do
  @moduledoc """
  ML-DSA-65 signing identities (NIST FIPS 204) using OTP's own `:crypto` --
  OTP 29 ships `mldsa65` next to `mlkem768`, so there is no dependency and
  no external binary to pin.

  An identity is a 4032-byte expanded private key and a 1952-byte public key.
  The *key id* is the sha256 of the public key, hex encoded: that is what a
  manifest records and what a verifier looks up, so "trusting a publisher"
  means knowing this id (or their `.pub` file) out of band.

  On-disk form is base64 text, one key per file (private: mode 0600):

      abyssal keygen --identity-key ~/.abyssal/id_ml-dsa-65
      # writes ~/.abyssal/id_ml-dsa-65 (private) and .pub (public)

  Signing is hedged (ML-DSA signs with fresh randomness), so two signatures
  over the same bytes differ -- only verification matters, never equality
  of signature bytes.
  """

  require Logger

  @alg :mldsa65
  @algorithm_name "ml-dsa-65"

  # FIPS 204 ML-DSA-65 sizes. Checked before handing anything to :crypto:
  # NIF calls raise on a wrong-sized key ("Can't create PKEY fromdata") or
  # signature rather than returning false, and key material is exactly the
  # kind of input that arrives from a file or another process.
  @public_key_bytes 1952
  @private_key_bytes 4032
  @signature_bytes 3309

  @type private_key :: binary()
  @type public_key :: binary()

  @doc "Expected byte length of an ML-DSA-65 public key."
  def public_key_bytes, do: @public_key_bytes
  @doc "Expected byte length of an ML-DSA-65 (expanded) private key."
  def private_key_bytes, do: @private_key_bytes
  @doc "Expected byte length of an ML-DSA-65 signature."
  def signature_bytes, do: @signature_bytes

  @doc "The algorithm name recorded in a manifest."
  @spec algorithm_name() :: String.t()
  def algorithm_name, do: @algorithm_name

  @doc "Generates a fresh ML-DSA-65 identity."
  @spec generate() :: %{public: public_key(), private: private_key(), key_id: String.t()}
  def generate do
    {public, private} = :crypto.generate_key(@alg, [])
    %{public: public, private: private, key_id: key_id(public)}
  end

  @doc "sha256 of the public key, lowercase hex. What a manifest records as signer_key_id."
  @spec key_id(public_key()) :: String.t()
  def key_id(public) when is_binary(public) do
    :crypto.hash(:sha256, public) |> Base.encode16(case: :lower)
  end

  @spec sign(binary(), private_key()) :: binary()
  def sign(data, private) when is_binary(data) and is_binary(private) do
    if byte_size(private) != @private_key_bytes do
      raise ArgumentError, "expected a #{@private_key_bytes}-byte ML-DSA-65 private key"
    end

    :crypto.sign(@alg, :none, data, private)
  end

  @doc """
  Verifies `signature` over `data` with `public`.

  Answers false -- never raises -- for a signature or public key of the
  wrong size: a caller checking an untrusted manifest should get "not
  verified", not a crash.
  """
  @spec verify(binary(), binary(), public_key()) :: boolean()
  def verify(data, signature, public)
      when is_binary(data) and is_binary(signature) and is_binary(public) do
    if byte_size(signature) == @signature_bytes and byte_size(public) == @public_key_bytes do
      :crypto.verify(@alg, :none, data, signature, public)
    else
      false
    end
  end

  def verify(_data, _signature, _public), do: false

  @doc "Base64 of a raw key or signature -- the encoding used in files and manifests."
  def encode(binary) when is_binary(binary), do: Base.encode64(binary)

  @spec decode(String.t()) :: {:ok, binary()} | :error
  def decode(text) when is_binary(text), do: Base.decode64(String.trim(text))

  @doc """
  Loads a private key file and its sibling `.pub`, and checks that the two
  actually belong together.

  The pair check is a real sign/verify probe rather than a length check:
  `:crypto` cannot derive the public key from an expanded private key, so
  the only way to know a mismatched pair (a copied private key next to
  someone else's public key, a truncated paste) is to sign something and
  verify it.
  """
  @spec load_private(Path.t()) ::
          {:ok, %{private: private_key(), public: public_key(), key_id: String.t()}}
          | {:error, term()}
  def load_private(path) do
    with {:ok, private} <- read_key(path, @private_key_bytes),
         {:ok, public} <- read_key(path <> ".pub", @public_key_bytes),
         :ok <- check_pair(private, public) do
      warn_if_readable_by_others(path)
      {:ok, %{private: private, public: public, key_id: key_id(public)}}
    end
  end

  # A warning, not a refusal: the key is usable either way, and refusing
  # would only turn a permissions slip into an outage. But it is the kind of
  # slip worth saying out loud -- the private key is the whole identity.
  defp warn_if_readable_by_others(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} when Bitwise.band(mode, 0o077) != 0 ->
        Logger.warning(
          "identity key #{path} is accessible to group/others " <>
            "(mode #{Integer.to_string(Bitwise.band(mode, 0o777), 8)}); chmod 600 it"
        )

      _ ->
        :ok
    end
  end

  defp read_key(path, expected_bytes) do
    case File.read(path) do
      {:ok, text} ->
        case decode(text) do
          {:ok, key} when byte_size(key) == expected_bytes ->
            {:ok, key}

          {:ok, key} ->
            {:error, {:identity_key_bad_size, path, byte_size(key), expected_bytes}}

          :error ->
            {:error, {:not_valid_base64, path}}
        end

      {:error, :enoent} ->
        {:error, {:identity_key_missing, path}}

      {:error, reason} ->
        {:error, {:identity_key_unreadable, path, reason}}
    end
  end

  defp check_pair(private, public) do
    probe = "abyssal identity key check"

    if verify(probe, sign(probe, private), public) do
      :ok
    else
      {:error, :identity_key_pair_mismatch}
    end
  end
end

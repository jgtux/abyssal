defmodule Abyssal.Grpc.AuthInterceptor do
  @moduledoc """
  Shared-secret bearer token for the gRPC surface.

  Active only when `ABYSSAL_AUTH_TOKEN` is set (`:auth_token` config); nil or
  empty means no authentication, which is the default and what a
  loopback-bound dev manager wants. With a token set, every RPC must carry
  `authorization: Bearer <token>` in its metadata or it is rejected
  `unauthenticated` before the handler runs -- the gRPC API had no
  authentication at all before this: anyone who could reach the port could
  publish, and could read any *plaintext* dataset (encrypted ones are gated
  by their key on every call, plaintext ones are not).

  Honest limits: one static shared secret, no per-client identity, no
  rotation, and it travels in the clear over HTTP/2. It stops a local
  process, a port forward or a misconfigured firewall from publishing or
  reading unencrypted datasets; it is not a substitute for TLS on an
  untrusted network.
  """

  @behaviour GRPC.Server.Interceptor

  @impl true
  def init(opts), do: opts

  @impl true
  def call(req, stream, next, _opts) do
    token = Application.get_env(:abyssal, :auth_token)
    # http_request_headers is the adapter's decoded request headers, keyed by
    # lowercase name -- the same map CORS reads.
    headers = Map.get(stream, :http_request_headers) || %{}

    if authorized?(headers, token) do
      next.(req, stream)
    else
      raise GRPC.RPCError, status: :unauthenticated, message: "missing or invalid bearer token"
    end
  end

  @doc """
  True when authentication is disabled (`token` nil/empty) or `headers`
  carries `authorization: Bearer <token>`.

  The comparison is constant-time: the token is a secret and a byte-by-byte
  compare leaks how much of a guess was right. (Hashing both sides first is
  what makes the comparison length-independent there -- `hash_equals/2`
  requires equal-length inputs.)
  """
  @spec authorized?(map(), String.t() | nil) :: boolean()
  def authorized?(_headers, nil), do: true
  def authorized?(_headers, ""), do: true

  def authorized?(headers, token) when is_binary(token) do
    case header(headers, "authorization") do
      "Bearer " <> presented -> same_token?(presented, token)
      _ -> false
    end
  end

  defp same_token?(presented, token) do
    :crypto.hash_equals(:crypto.hash(:sha256, presented), :crypto.hash(:sha256, token))
  end

  # decode_headers/1 lowercases header names, but a map assembled by hand
  # (tests, future adapters) should not have to.
  defp header(headers, name) do
    headers[name] ||
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(to_string(key)) == name, do: value
      end)
  end
end

defmodule Abyssal.Grpc.AuthInterceptorTest do
  use ExUnit.Case, async: true

  alias Abyssal.Grpc.AuthInterceptor

  @token "s3cr3t-token"

  test "no token configured means authentication is off" do
    assert AuthInterceptor.authorized?(%{}, nil)
    assert AuthInterceptor.authorized?(%{}, "")
    assert AuthInterceptor.authorized?(%{"authorization" => "Bearer whatever"}, nil)
  end

  test "a correct bearer token passes" do
    assert AuthInterceptor.authorized?(
             %{"authorization" => "Bearer #{@token}"},
             @token
           )
  end

  test "a missing, malformed or wrong token is rejected" do
    refute AuthInterceptor.authorized?(%{}, @token)
    refute AuthInterceptor.authorized?(%{"authorization" => "Bearer wrong"}, @token)
    refute AuthInterceptor.authorized?(%{"authorization" => "Basic #{@token}"}, @token)
    refute AuthInterceptor.authorized?(%{"authorization" => @token}, @token)
    # No prefix leaking through, no acceptance of a shorter guess.
    refute AuthInterceptor.authorized?(
             %{"authorization" => "Bearer #{String.slice(@token, 0, 4)}"},
             @token
           )
  end

  test "the header name is matched whatever the case of the map key" do
    assert AuthInterceptor.authorized?(%{"Authorization" => "Bearer #{@token}"}, @token)
    assert AuthInterceptor.authorized?(%{"AUTHORIZATION" => "Bearer #{@token}"}, @token)
  end

  # The token is a secret; comparing hashes keeps the comparison length-
  # independent and constant-time.
  test "a token of a different length does not crash the comparison" do
    refute AuthInterceptor.authorized?(%{"authorization" => "Bearer x"}, @token)

    refute AuthInterceptor.authorized?(
             %{"authorization" => "Bearer #{String.duplicate("x", 500)}"},
             @token
           )
  end
end

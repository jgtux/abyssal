defmodule Abyssal.Grpc.Endpoint do
  @moduledoc """
  The gRPC endpoint: both servers, behind the bearer-token interceptor.

  An endpoint module rather than `servers:` straight to the supervisor,
  because interceptors only attach through an endpoint (`GRPC.Endpoint`).
  """

  use GRPC.Endpoint

  intercept(Abyssal.Grpc.AuthInterceptor)
  run(Abyssal.Grpc.ManagerServer)
  run(Abyssal.Grpc.ZfsMonitorServer)
end

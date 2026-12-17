defmodule Abyssal.Application do
  use Application

  def start(_type, _args) do
    port = Application.get_env(:abyssal, :grpc_port, 50051)
    ip = Application.get_env(:abyssal, :bind_ip, {127, 0, 0, 1})

    children = [
      Abyssal.ZfsMonitor.Cache,
      # Before the gRPC listener: ReadRange/MountDataset call into it, and
      # it must have cleaned up any stale mounts before the first request.
      Abyssal.Datasets.Mounts,
      {
        GRPC.Server.Supervisor,
        # Endpoint, not `servers:`: interceptors only attach through an
        # endpoint (Abyssal.Grpc.Endpoint puts the bearer-token check in
        # front of both servers).
        # Localhost unless ABYSSAL_BIND_IP says otherwise: the API has no
        # transport security, and without ABYSSAL_AUTH_TOKEN no
        # authentication either.
        endpoint: Abyssal.Grpc.Endpoint, port: port, start_server: true, adapter_opts: [ip: ip]
      }
    ]

    opts = [strategy: :one_for_one, name: Abyssal.Supervisor]
    Supervisor.start_link(children, opts)
  end
end

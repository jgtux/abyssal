defmodule Abyssal.Datasets.CompressionPolicyTest do
  use ExUnit.Case, async: true

  alias Abyssal.Datasets.CompressionPolicy

  # Every one of these answered :archive under the old 70%-of-pool-capacity
  # escalation. The escalation is gone: measured, level 9 over level 8 bought
  # 0-3% of archive size for 2.6-3.8x the publish CPU (see the moduledoc).
  # These cases stay as the guard against reintroducing it from capacity
  # alone.
  for {label, stats} <- [
        {"nil stats", nil},
        {"an empty pool list", %{pools: []}},
        {"a pool well under the old threshold", %{pools: [%{capacity_percent: 40}]}},
        {"a pool at the old threshold", %{pools: [%{capacity_percent: 70}]}},
        {"a pool at the old archive threshold", %{pools: [%{capacity_percent: 86}]}},
        {"a pool essentially full", %{pools: [%{capacity_percent: 99}]}},
        {"one full pool among healthy ones",
         %{pools: [%{capacity_percent: 12}, %{capacity_percent: 88}]}}
      ] do
    test "#{label} resolves to :balanced" do
      assert CompressionPolicy.resolve_dynamic_profile(unquote(Macro.escape(stats))) == :balanced
    end
  end

  test "the no-argument form Publisher calls also resolves to :balanced" do
    assert CompressionPolicy.resolve_dynamic_profile() == :balanced
  end
end

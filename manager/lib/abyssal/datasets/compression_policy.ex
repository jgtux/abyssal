defmodule Abyssal.Datasets.CompressionPolicy do
  @moduledoc """
  Chooses the compression profile for a publish that didn't name one.

  Always `:balanced`.

  This module used to escalate to `:archive` once any pool passed 70% of its
  capacity (README's Dynamic Compression Behavior: <70% balanced, >70%
  stronger, >85% archive). That escalation is gone, because measuring it
  showed it doesn't buy what it was for:

  - `mkdwarfs -l` ratio saturates while its cost explodes. On a 64 MiB text
    corpus: `-l 4` 1.3 s / 5.8x, `-l 8` 12.9 s / 7.6x, `-l 9` 49 s / 7.8x
    (see `bench/publish_read.exs`). Level 9 over level 8 is 3% of archive
    size for 3.8x the publish CPU, and on a 30%-incompressible dataset it is
    0% for 2.6x.
  - It fired exactly when the pool was under pressure, i.e. when a
    multi-minute publish is least welcome.
  - And compression level is the wrong lever for capacity anyway: level 9
    saves kilobytes where retention or another pool saves gigabytes.

  Kept as a module rather than deleted because it is the one place a
  capacity-aware policy would live -- a policy that knows the *artifact's own
  compressibility* (source bytes vs. `archive_sha256`-described archive size,
  both already in the manifest), which is what actually decides whether a
  stronger level can help. Capacity alone never could.
  """

  @type profile :: :balanced

  @spec resolve_dynamic_profile() :: profile()
  def resolve_dynamic_profile, do: :balanced

  # Kept so callers holding stats can keep handing them over: the answer no
  # longer depends on them, and that is the point.
  @spec resolve_dynamic_profile(nil | %{optional(:pools) => [map()]}) :: profile()
  def resolve_dynamic_profile(_stats), do: :balanced
end

defmodule Alavi.ProbeRead do
  @moduledoc """
  One identity read of a probe of a unit with no profile: the read a
  profile's identity section names for `check`, at that profile's own
  address, and what came back, the words or why there were none. Every read
  of one probe carries the same `probed_at`. Nothing is decoded here; the
  store reads the words.
  """

  alias Alavi.{MissedRead, Profile, Reading}
  alias Alavi.Modbus.Client
  alias Alavi.Profile.Identity

  @enforce_keys [:endpoint, :unit_id, :probed_at, :profile, :profile_version, :check, :outcome]
  defstruct @enforce_keys

  @type failure :: Client.error() | {:unreachable, {:socket, term()}}
  @type outcome :: {:ok, [0..0xFFFF, ...]} | {:error, failure()}

  @typedoc "`probed_at` is the collector's UTC clock when the probe of the unit started."
  @type t :: %__MODULE__{
          endpoint: Reading.endpoint(),
          unit_id: 1..247,
          probed_at: DateTime.t(),
          profile: String.t(),
          profile_version: Profile.version(),
          check: Identity.check(),
          outcome: outcome()
        }

  # contract: test/alavi/wire_test.exs "ProbeRead.to_wire/1"
  @spec to_wire(t()) :: %{String.t() => term()}
  def to_wire(%__MODULE__{} = p) do
    {words, reason, code, detail} = outcome(p.outcome)

    %{
      "endpoint" => %{"host" => p.endpoint.host, "port" => p.endpoint.port},
      "unit_id" => p.unit_id,
      "probed_at" => DateTime.to_iso8601(p.probed_at),
      "profile" => p.profile,
      "profile_version" => p.profile_version,
      "check" => Atom.to_string(p.check),
      "words" => words,
      "reason" => reason,
      "exception_code" => code,
      "detail" => detail
    }
  end

  defp outcome({:ok, words}), do: {words, nil, nil, nil}

  defp outcome({:error, failure}) do
    {reason, code, detail} = MissedRead.wire_reason(failure)
    {nil, reason, code, detail}
  end
end

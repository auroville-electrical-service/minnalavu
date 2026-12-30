defmodule Mix.Tasks.Alavi.ClockWrite do
  @shortdoc "Copies one meter, writes its clock once, and copies it again"
  @moduledoc """
  One clock write to one meter, run by hand (`Alavi.ClockTrial`):

      mix alavi.clock_write --host 192.0.2.10 --port 502 --framing tcp --unit 1 \\
        --model elite_440 --kind adjust --to ntp --zone +05:30 \\
        --ntp pool.ntp.org --out ../data/clock-trial/440-adjust

  - `--kind adjust` writes the clock register, at most 120 s from the
    meter's time; `--kind small_set`, for a 500, writes `MtrTimeSet` under
    the same bound. Both wait up to about 5 minutes for the meter's clock to
    be clear of a quarter hour. `--kind set` writes `MtrTimeSet`, any
    distance, at once.
  - `--to ntp` aims at NTP time in the meter's zone (`--zone`, its offset
    from UTC); `--to meter` at the meter's own time. A 500 takes a written
    time as UTC, so `--zone` must be the offset the meter itself is set to.
    `--plus <seconds>` is added to either, so a clock can be stepped off on
    purpose, or stepped part of the way. The target is rounded to the second,
    so the largest step forward from `--to meter` is `--plus 119`; a longer
    one is refused, after the first copy.
  - `--out` must not exist yet: the copies, clock reads and NTP check go to
    a buffer there, and the write and each step's outcome to `trial.json`.

  The meter is copied in full first; nothing is written unless that copy
  finished and an NTP server answered. Never point it at an endpoint the
  existing monitoring server polls.
  """

  use Mix.Task

  alias Alavi.{ClockTrial, Profile}

  @profiles Path.expand("../../../../contract/profiles", __DIR__)
  # ConfigView's own timeout; a gateway's 0A/0B is sent again up to twice.
  @timeout_ms 3_500
  @retries 2

  @switches [
    host: :string,
    port: :integer,
    framing: :string,
    unit: :integer,
    model: :string,
    kind: :string,
    to: :string,
    plus: :integer,
    zone: :string,
    ntp: :keep,
    out: :string
  ]
  @required [:host, :port, :framing, :unit, :model, :kind, :to, :zone, :ntp, :out]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config")

    case parse(args) do
      {:ok, trial} -> report(ClockTrial.run(trial), trial)
      {:error, why} -> Mix.raise(why)
    end
  end

  defp report(:ok, trial), do: Mix.shell().info("done: #{Path.join(trial.out_dir, "trial.json")}")
  defp report({:error, why}, trial), do: Mix.raise("#{why} (#{trial.out_dir}/trial.json)")

  @doc false
  @spec parse([String.t()]) :: {:ok, ClockTrial.t()} | {:error, String.t()}
  def parse(args) do
    with {:ok, opts} <- switches(args),
         {:ok, framing} <-
           pick(opts[:framing], %{"tcp" => :tcp, "rtu_over_tcp" => :rtu_over_tcp}, "--framing"),
         {:ok, kind} <-
           pick(
             opts[:kind],
             %{"adjust" => :adjust, "small_set" => :small_set, "set" => :set},
             "--kind"
           ),
         {:ok, base} <- pick(opts[:to], %{"ntp" => :ntp, "meter" => :meter}, "--to"),
         {:ok, zone} <- zone(opts[:zone]),
         {:ok, profile} <- profile(opts[:model]),
         :ok <- fresh(opts[:out]),
         :ok <- unit(opts[:unit]) do
      {:ok,
       %ClockTrial{
         host: opts[:host],
         port: opts[:port],
         framing: framing,
         unit_id: opts[:unit],
         profile: profile,
         kind: kind,
         base: base,
         plus_s: Keyword.get(opts, :plus, 0),
         zone_offset_s: zone,
         ntp_servers: Keyword.get_values(opts, :ntp),
         ntp_port: 123,
         out_dir: Path.expand(opts[:out]),
         timeout_ms: @timeout_ms,
         retries: @retries
       }}
    end
  end

  defp switches(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        case Enum.reject(@required, &Keyword.has_key?(opts, &1)) do
          [] -> {:ok, opts}
          missing -> {:error, "missing #{Enum.map_join(missing, ", ", &"--#{&1}")}"}
        end

      {_opts, rest, invalid} ->
        {:error, "not understood: #{inspect(rest ++ Enum.map(invalid, &elem(&1, 0)))}"}
    end
  end

  defp pick(value, choices, switch) do
    case Map.fetch(choices, value) do
      {:ok, choice} -> {:ok, choice}
      :error -> {:error, "#{switch} is one of #{choices |> Map.keys() |> Enum.join(", ")}"}
    end
  end

  defp zone(<<sign, h::binary-size(2), ":", m::binary-size(2)>>) when sign in [?+, ?-] do
    with {hours, ""} when hours in 0..14 <- Integer.parse(h),
         {minutes, ""} when minutes in 0..59 <- Integer.parse(m) do
      {:ok, if(sign == ?+, do: 1, else: -1) * (hours * 3600 + minutes * 60)}
    else
      _ -> {:error, "--zone is an offset from UTC, as +05:30"}
    end
  end

  defp zone(_zone), do: {:error, "--zone is an offset from UTC, as +05:30"}

  defp profile(model) do
    with {:ok, profiles} <- Profile.load_dir(@profiles) do
      case Map.fetch(profiles, model) do
        {:ok, %Profile{meter_clock: %{}} = profile} -> {:ok, profile}
        {:ok, _profile} -> {:error, "#{model} has no meter clock"}
        :error -> {:error, "--model is one of #{profiles |> Map.keys() |> Enum.join(", ")}"}
      end
    end
  end

  defp fresh(out) do
    if File.exists?(out), do: {:error, "#{out} exists; give a new --out"}, else: :ok
  end

  defp unit(unit) when unit in 1..247, do: :ok
  defp unit(_unit), do: {:error, "--unit is 1 to 247"}
end

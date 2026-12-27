defmodule Alavi.Live.Sample do
  @moduledoc """
  A meter's live values at one moment. `setup` was read when the watch last
  opened the meter, as its `serial` and `product_code` were; a nil in it is a
  register the meter does not have. `meter_time` is the meter's own clock,
  read with the values; nil when its profile has none in a block read.
  """

  alias Alavi.Live

  @enforce_keys [:serial, :product_code, :setup, :at, :meter_time, :values]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          serial: String.t(),
          product_code: String.t(),
          setup: %{String.t() => Decimal.t() | Live.code() | nil},
          at: DateTime.t(),
          meter_time: NaiveDateTime.t() | nil,
          values: %{String.t() => Decimal.t() | nil}
        }
end

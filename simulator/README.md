# simulator

A Modbus endpoint that serves Elite register maps (`contract/profiles/`) on
daisy-chained unit ids, over Modbus TCP or RTU over TCP, with injectable faults
(`Simulator.Faults`): silent meters or reads, refused reads, a busy endpoint,
noise, bad CRC, slow responses, word-order variants, a connection limit,
dropped requests and connections, lost and refused selector writes, and the
gateway's habits seen on site: exception 0B for a unit it did not reach,
a bare two-byte `0B` reply, and a Modbus TCP reply padded with its own RTU
CRC. Behind the selector writes each meter holds billing histories, daily
snapshots and load-survey days, stamped by its own drifting clock
(`Simulator.Stores`), and refuses what its model refuses (`Simulator.Meter`).
An Elite 500 gives its UTC offset by the vendor's function code 65.

```sh
bin/dev simulator mix simulator.run --port 5020 --framing tcp --meter 1:elite_440 --meter 3:elite_500
bin/dev simulator mix simulator.run --port 5020 --framing tcp --meter 1:elite_440 --days 34 --clock-offset -99 --clock-drift 23
```

In tests: `start_supervised!({Simulator, framing: :tcp, meters: [...]})`; see
`Simulator` and `Simulator.Faults`.

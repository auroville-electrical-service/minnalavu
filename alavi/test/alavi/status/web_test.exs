defmodule Alavi.Status.WebTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase
  import ExUnit.CaptureLog

  alias Alavi.{FirmwareRead, Pollers, Reading, Settings, Status}
  alias Alavi.Live.Viewer
  alias Alavi.Status.{Snapshot, Web}
  alias Simulator.Meter

  @moduletag :tmp_dir
  @now ~U[2026-11-14 10:00:00Z]
  @example Path.expand("../../../rel/overlays/settings.example.json", __DIR__)
  @token "tok.SECRET-7f3a.sig"
  @hostile "<script>alert(1)</script>"

  defp settings do
    json = @example |> File.read!() |> JSON.decode!() |> put_in(["server", "token"], @token)
    {:ok, settings} = Settings.parse(json)
    settings
  end

  defp web(status, dir, live \\ [viewer: :no_viewer, pollers: :no_pollers]),
    do: [port: 0, allow: [], status: status, root: dir] ++ live

  # A status for one endpoint with meters 1 and 3, and its page on a free port.
  defp start!(dir, allow \\ []) do
    name = :"status_#{System.unique_integer([:positive])}"

    opts = [
      config: config!([endpoint(5020, "tcp", [meter(1, "elite_440"), meter(3, "elite_440")])]),
      settings: Settings.shown(settings()),
      version: "0.1.0",
      buffer: :no_such_buffer,
      file: Path.join(dir, "status.json"),
      clock: fn -> @now end,
      tick_ms: 60_000,
      name: name
    ]

    start_supervised!({Status, opts})
    web = Keyword.put(web(name, dir), :allow, allow)
    port = {Web, web} |> start_supervised!() |> web_port()
    :ok = eventually!(fn -> Status.read(name).buffer != nil end)
    {name, port}
  end

  defp reading(unit, serial) do
    %Reading{
      endpoint: %{host: "127.0.0.1", port: 5020},
      unit_id: unit,
      meter_serial: serial,
      product_code: @hostile,
      profile: "elite_440",
      profile_version: 1,
      register_key: "active_energy_import",
      timestamp: @now,
      value: Decimal.new("1234.500")
    }
  end

  # One request on its own connection; returns the status code, headers (lowercased names) and body.
  defp request(port, method, path, host \\ :default, more \\ []) do
    host = if host == :default, do: "127.0.0.1:#{port}", else: host
    host_line = if host, do: "Host: #{host}\r\n", else: ""
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    exchange(socket, method, path, host_line, more)
  end

  # The same from one address to another, both this machine's own.
  defp request_between(from, to, port, host) do
    {:ok, socket} = :gen_tcp.connect(to, port, [:binary, active: false, ip: from])
    exchange(socket, "GET", "/status.json", "Host: #{host}\r\n", [])
  end

  defp exchange(socket, method, path, host_line, more) do
    more = Enum.map(more, fn {name, value} -> "#{name}: #{value}\r\n" end)
    head = ["#{method} #{path} HTTP/1.1\r\n", host_line, more, "Connection: close\r\n\r\n"]
    :ok = :gen_tcp.send(socket, head)

    [head, body] = socket |> recv_all("") |> String.split("\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> <<code::binary-size(3)>> <> _ | lines] = String.split(head, "\r\n")
    {String.to_integer(code), headers(lines), body}
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp headers(lines) do
    Map.new(lines, fn line ->
      [name, value] = String.split(line, ":", parts: 2)
      {String.downcase(name), String.trim(value)}
    end)
  end

  describe "start_link/1" do
    test "listens on 127.0.0.1 only", %{tmp_dir: dir} do
      {_status, port} = start!(dir)

      listening =
        for socket <- Port.list(),
            Port.info(socket, :name) == {:name, ~c"tcp_inet"},
            {:ok, {ip, ^port}} <- [:inet.sockname(socket)],
            do: ip

      assert listening == [{127, 0, 0, 1}]
    end

    test "a port already taken is logged, and the server is not started", %{tmp_dir: dir} do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          assert :ignore = Web.start_link(Keyword.put(web(:no_status, dir), :port, port))
        end)

      assert log =~ "cannot listen on 127.0.0.1:#{port}"
    end
  end

  describe "GET /" do
    test "is a search, which finds a meter by its serial and may submit only here",
         %{tmp_dir: dir} do
      {status, port} = start!(dir)
      Status.round(status, [reading(1, @hostile), reading(3, "SIM-3")])
      :ok = eventually!(fn -> hd(Status.read(status).endpoints).rounds != [] end)

      {200, headers, body} = request(port, "GET", "/")
      assert headers["content-security-policy"] =~ "form-action 'self'"
      assert body =~ ~s|<form action="/" method="get">|
      refute body =~ "http-equiv"
      refute body =~ "Meters found"

      {200, _, found} = request(port, "GET", "/?q=sim-3")
      assert found =~ ~s|<a href="/endpoint/1/meter/3">SIM-3</a>|
      refute found =~ "/endpoint/1/meter/1"

      {200, _, hostile} = request(port, "GET", "/?q=%3Cscript%3E+u1")
      assert hostile =~ ~s|value="&lt;script&gt; u1"|
      assert hostile =~ ~s|<a href="/endpoint/1/meter/1">|
      refute hostile =~ "<script"
    end

    test "a query that is not one search gets 404", %{tmp_dir: dir} do
      {_status, port} = start!(dir)

      for query <- ["", "q", "x=1", "q=1&q=2", "q=1&x=2", "q=%ff"] do
        assert {404, _, _} = request(port, "GET", "/?" <> query)
      end

      # httpd refuses a malformed escape itself.
      assert {400, _, _} = request(port, "GET", "/?q=%zz")
    end
  end

  describe "GET /collector" do
    test "escapes what devices sent, and flags a serial mismatch", %{tmp_dir: dir} do
      {status, port} = start!(dir)
      Status.round(status, [reading(1, @hostile), reading(3, "SIM-3")])
      Status.raw_lines(status, ["unit 1: reply <img src=x onerror=alert(2)>"])
      :ok = eventually!(fn -> Status.read(status).raw_lines != [] end)

      {200, headers, body} = request(port, "GET", "/collector")

      assert headers["content-type"] == "text/html; charset=utf-8"
      assert body =~ ~s|<meta http-equiv="refresh" content="5">|
      refute body =~ "<script"
      refute body =~ "<img"
      assert body =~ "unit 1 serial &lt;script&gt;alert(1)&lt;/script&gt; "
      assert body =~ "&lt;img src=x onerror=alert(2)&gt;"
      assert [_one] = Regex.scan(~r/MISMATCH/, body)
      assert body =~ ~s|<a href="/endpoint/1">127.0.0.1:5020</a>|
      refute body =~ ~r/<(form|button|input|script)/i
    end

    test "answers with headers that keep it from being cached, sniffed or framed", %{tmp_dir: dir} do
      {_status, port} = start!(dir)
      {200, headers, _body} = request(port, "GET", "/")

      assert headers["cache-control"] == "no-store"
      assert headers["x-content-type-options"] == "nosniff"
      assert headers["content-security-policy"] =~ "default-src 'none'"
      refute Map.has_key?(headers, "server")
    end

    test "HEAD answers the headers without the body", %{tmp_dir: dir} do
      {_status, port} = start!(dir)
      {200, headers, body} = request(port, "HEAD", "/")
      assert body == ""
      assert String.to_integer(headers["content-length"]) > 0
    end
  end

  describe "GET /endpoint/<n>" do
    test "is the endpoint's page, escaped, with a mismatch flagged",
         %{tmp_dir: dir} do
      {status, port} = start!(dir)
      Status.round(status, [reading(1, @hostile), reading(3, "SIM-3")])
      :ok = eventually!(fn -> hd(Status.read(status).endpoints).rounds != [] end)

      {200, headers, body} = request(port, "GET", "/endpoint/1")

      assert headers["content-type"] == "text/html; charset=utf-8"
      assert body =~ ~s|<meta http-equiv="refresh" content="5">|
      assert body =~ "<h1>alavi endpoint 127.0.0.1:5020</h1>"
      refute body =~ "<script"
      assert body =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert [_one] = Regex.scan(~r/MISMATCH/, body)
      refute body =~ ~r/<(form|button|input|script)/i
    end
  end

  describe "GET /status.json" do
    test "is the snapshot as status.json holds it", %{tmp_dir: dir} do
      {status, port} = start!(dir)
      {200, headers, body} = request(port, "GET", "/status.json")
      assert headers["content-type"] == "application/json"
      assert body == Snapshot.to_json(Status.read(status))
    end
  end

  # A simulated 440 at unit 1 and 500 at unit 3, polled, and the pages of their endpoint.
  defp start_live!(dir) do
    n = System.unique_integer([:positive])
    {status, viewer, pollers} = {:"status_#{n}", :"viewer_#{n}", :"pollers_#{n}"}
    m440 = Meter.new(1, Simulator.Profile.load!("elite_440"))
    m500 = Meter.new(3, Simulator.Profile.load!("elite_500"))
    {sim, meter_port} = start_chain!(:tcp, [m440, m500])

    config =
      config!([endpoint(meter_port, "tcp", [meter(1, "elite_440"), meter(3, "elite_500")])])

    start_supervised!(
      {Status,
       config: config,
       settings: [],
       version: "0.1.0",
       buffer: :no_such_buffer,
       file: Path.join(dir, "status.json"),
       clock: &DateTime.utc_now/0,
       tick_ms: 60_000,
       name: status}
    )

    start_supervised!(
      {Pollers,
       config: config,
       sink: {Alavi.TestSink, self()},
       clock: &DateTime.utc_now/0,
       raw_log: raw_log(),
       status: status,
       selectors_dir: selectors_dir!(),
       watch: %{every_ms: 50, keep_ms: 60_000, limit_ms: 60_000},
       name: pollers}
    )

    start_supervised!({Viewer, name: viewer})
    live = [viewer: viewer, pollers: pollers]
    port = {Web, web(status, dir, live)} |> start_supervised!() |> web_port()
    {sim, port}
  end

  defp token(port, page) do
    {200, _headers, body} = request(port, "GET", page)
    [_, token] = Regex.run(~r/data-token="([^"]+)"/, body)
    token
  end

  defp from_page(port, token),
    do: [{"Origin", "http://127.0.0.1:#{port}"}, {"X-Alavi-Token", token}, {"Content-Length", 0}]

  describe "GET /endpoint/<n>/meter/<unit>" do
    test "shows the meter's names as last read, escaped, and those not given", %{tmp_dir: dir} do
      {status, port} = start!(dir)

      Status.firmware(status, %FirmwareRead{
        endpoint: %{host: "127.0.0.1", port: 5020},
        unit_id: 1,
        meter_serial: "SIM-1",
        product_code: "ELITE440-445",
        timestamp: @now,
        software: @hostile,
        firmware_1: "SIM-F1",
        firmware_2: nil,
        modbus_version: "0100"
      })

      :ok = eventually!(fn -> hd(hd(Status.read(status).endpoints).meters).firmware != nil end)
      {200, _headers, body} = request(port, "GET", "/endpoint/1/meter/1")

      refute body =~ "<script>"
      assert body =~ "&lt;script&gt;alert(1)&lt;/script&gt; / SIM-F1 / "
      assert body =~ ~s|<span class="note">not given</span> / 0100 at 2026-11-14T10:00:00Z|
    end

    test "is the one page with a script, its own, and no refresh", %{tmp_dir: dir} do
      {_status, port} = start!(dir)
      {200, headers, body} = request(port, "GET", "/endpoint/1/meter/3")
      assert headers["content-security-policy"] =~ "script-src 'self'; connect-src 'self'"
      assert headers["content-security-policy"] =~ "default-src 'none'"
      assert Regex.scan(~r/<script[^>]*>/, body) == [[~s|<script src="/live.js" defer>|]]
      refute body =~ "http-equiv"

      {200, headers, script} = request(port, "GET", "/live.js")
      assert headers["content-type"] == "text/javascript; charset=utf-8"
      assert script =~ "X-Alavi-Token"
      {200, headers, _body} = request(port, "GET", "/")
      refute headers["content-security-policy"] =~ "script-src"
    end

    test "a unit or an endpoint not in the config gets 404", %{tmp_dir: dir} do
      {_status, port} = start!(dir)

      for path <- ~w(/endpoint/1/meter/2 /endpoint/2/meter/1 /endpoint/1/meter/x
                     /endpoint/1/meter/ /endpoint/1/meter /endpoint/1/meter/01) do
        assert {404, _, _} = request(port, "GET", path)
      end
    end
  end

  describe "POST /endpoint/<n>/meter/<unit>/watch" do
    @start "/endpoint/1/meter/1/watch"

    test "starts a watch, shown by its ID until it is stopped", %{tmp_dir: dir} do
      {sim, port} = start_live!(dir)
      Simulator.live(sim, 1, "voltage_l1", Decimal.new("231.5"))
      by_page = from_page(port, token(port, "/endpoint/1/meter/1"))
      assert {200, _, id} = request(port, "POST", @start, :default, by_page)

      :ok =
        eventually!(fn ->
          {200, _, json} = request(port, "GET", "/watch/#{id}")
          %{"over" => false, "html" => html} = JSON.decode!(json)
          html =~ "231.5000"
        end)

      assert {409, _, "Unit 1 on the same line is being watched" <> _} =
               request(port, "POST", "/endpoint/1/meter/3/watch", :default, by_page)

      assert {200, _, _} = request(port, "POST", "/watch/#{id}/stop", :default, by_page)

      :ok =
        eventually!(fn ->
          {200, _, json} = request(port, "GET", "/watch/#{id}")

          JSON.decode!(json) == %{
            "over" => true,
            "html" => ~s|<p><span class="warn">Stopped.</span></p>|
          }
        end)
    end

    test "is refused unless this site's own page asks", %{tmp_dir: dir} do
      {_sim, port} = start_live!(dir)
      token = token(port, "/endpoint/1/meter/1")
      own = "http://127.0.0.1:#{port}"

      for headers <- [
            [],
            [{"X-Alavi-Token", token}],
            [{"Origin", own}],
            [{"Origin", own}, {"X-Alavi-Token", token <> "x"}],
            [{"Origin", own}, {"X-Alavi-Token", ""}],
            [{"Origin", "http://evil.example"}, {"X-Alavi-Token", token}],
            [{"Origin", "null"}, {"X-Alavi-Token", token}],
            [{"Origin", "http://localhost:#{port}"}, {"X-Alavi-Token", token}]
          ],
          path <- [@start, "/watch/some-id/stop"] do
        headers = [{"Content-Length", 0} | headers]
        assert {403, _, "Refused" <> _} = request(port, "POST", path, :default, headers)
      end

      by_page = from_page(port, token)
      assert {421, _, _} = request(port, "POST", @start, "evil.example:#{port}", by_page)
      assert {405, %{"allow" => "POST"}, _} = request(port, "GET", @start)
      # Nothing above started one.
      assert {200, _, _id} = request(port, "POST", @start, :default, by_page)
    end

    test "says so when the collector's pollers or viewer are not running", %{tmp_dir: dir} do
      {_status, port} = start!(dir)
      by_page = from_page(port, token(port, "/endpoint/1/meter/1"))
      assert {409, _, body} = request(port, "POST", @start, :default, by_page)
      assert body =~ "not reading this line just now"
      assert {503, _, _} = request(port, "GET", "/watch/some-id")
      assert {503, _, _} = request(port, "POST", "/watch/some-id/stop", :default, by_page)
    end

    test "a watch not known gets 404", %{tmp_dir: dir} do
      {_sim, port} = start_live!(dir)
      by_page = from_page(port, token(port, "/endpoint/1/meter/1"))
      assert {404, _, _} = request(port, "GET", "/watch/some-id")
      assert {404, _, _} = request(port, "POST", "/watch/some-id/stop", :default, by_page)
    end
  end

  describe "requests" do
    test "the token appears in neither response", %{tmp_dir: dir} do
      {_status, port} = start!(dir)

      for path <- ["/collector", "/status.json"] do
        {200, _headers, body} = request(port, "GET", path)
        assert body =~ "server.url"
        refute body =~ "SECRET"
      end
    end

    test "a Host other than 127.0.0.1 or localhost on this port gets 421", %{tmp_dir: dir} do
      {_status, port} = start!(dir)
      assert {200, _, _} = request(port, "GET", "/", "localhost:#{port}")

      for host <- ["evil.example:#{port}", "127.0.0.1", "localhost:1", "10.0.0.5:#{port}"] do
        assert {421, _, body} = request(port, "GET", "/status.json", host)
        refute body =~ "endpoints"
      end

      # Without a Host, httpd refuses HTTP/1.1 itself; HTTP/1.0 is refused here, and httpd
      # sends 421 to an HTTP/1.0 client as 403, which that version has.
      capture_log(fn -> assert {400, _, _} = request(port, "GET", "/status.json", nil) end)
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "GET /status.json HTTP/1.0\r\n\r\n")
      assert "HTTP/1.0 403 " <> rest = recv_all(socket, "")
      refute rest =~ "endpoints"
    end

    @other {127, 0, 0, 2}
    @stranger {127, 0, 0, 3}

    test "another machine is answered only if allowed, at this machine's address or name",
         %{tmp_dir: dir} do
      {_status, port} = start!(dir, [@other])
      {:ok, name} = :inet.gethostname()
      name = name |> to_string() |> String.downcase()

      for host <- ["127.0.0.2", name, name <> ".local"] do
        assert {200, _, _} = request_between(@other, @other, port, "#{host}:#{port}")
      end

      for host <- ["localhost:#{port}", "evil.example:#{port}", name] do
        assert {421, _, _} = request_between(@other, @other, port, host)
      end

      assert {200, _, _} = request(port, "GET", "/")
      assert {403, _, body} = request_between(@stranger, @other, port, "127.0.0.2:#{port}")
      assert body =~ "127.0.0.3 is not in this collector's status.allow"
      refute body =~ "endpoints"
    end

    test "with none allowed, no address but 127.0.0.1 listens", %{tmp_dir: dir} do
      {_status, port} = start!(dir)
      assert {:error, :econnrefused} = :gen_tcp.connect(@other, port, [])
    end

    test "a method other than GET or HEAD gets 405", %{tmp_dir: dir} do
      {_status, port} = start!(dir)

      for method <- ["POST", "PUT", "DELETE", "PATCH", "OPTIONS"] do
        assert {405, %{"allow" => "GET, HEAD"}, _} = request(port, method, "/")
      end
    end

    test "any other path gets 404", %{tmp_dir: dir} do
      {_status, port} = start!(dir)

      paths =
        ["/index.html", "/status.json/", "/../settings.json", "/?x=1", "/status"] ++
          ["/endpoint/2", "/endpoint/0", "/endpoint/01", "/endpoint/-1", "/endpoint/1/"] ++
          ["/endpoint/x", "/endpoint/", "/endpoint", "/endpoint/1?x=1", "/endpoint/9999999"]

      for path <- paths do
        assert {404, _, _} = request(port, "GET", path)
      end
    end

    test "a status that is not running gets 503, and the server goes on", %{tmp_dir: dir} do
      pid = start_supervised!({Web, web(:no_such_status, dir)})
      port = web_port(pid)
      assert {503, _, _} = request(port, "GET", "/")
      assert Process.alive?(pid)
    end
  end
end

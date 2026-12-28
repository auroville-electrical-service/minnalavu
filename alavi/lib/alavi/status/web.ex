defmodule Alavi.Status.Web do
  @refresh_s 5

  @moduledoc """
  The status page's HTTP server, on OTP's `:httpd`. It answers this machine,
  and the machines whose addresses are in `allow`; any other gets 403. With
  none allowed it binds 127.0.0.1, and the network cannot reach it. There is no
  login and no TLS, so whoever holds an allowed address sees every page and may
  start a watch: the host's firewall should admit the same addresses only.

  `GET /` is the home page (`Alavi.Status.HomePage`), and `GET /?q=<words>` the
  same with the meters found. `GET /collector` is the collector's state in full
  (`Alavi.Status.CollectorPage`) and `GET /endpoint/<n>` the page of the `n`th
  endpoint in the polling config, from 1 (`Alavi.Status.EndpointPage`), both
  refreshing every #{@refresh_s} s; `GET /status.json` is the snapshot as `status.json`
  holds it. `GET /endpoint/<n>/meter/<unit>` is a meter's page
  (`Alavi.Status.MeterPage`), the one page with a script, `GET /live.js`.
  Its requests are the only ones that act, and only to read the meter:
  `POST /endpoint/<n>/meter/<unit>/watch` starts a watch and answers its ID,
  `GET /watch/<id>` answers what it has to show, and keeps it going, and
  `POST /watch/<id>/stop` ends it. A `POST` must come from this site (its
  `Origin`) and carry the token in the page, new at each start, or it gets 403.

  `HEAD` of any page answers the same headers. A `Host` other than the address the
  request came in on, this machine's name (alone or in `.local`), or `localhost`
  for 127.0.0.1, with the port, gets 421, against DNS rebinding; another method 405;
  another path 404; a status that does not answer, 503.

  If the server cannot start (the port taken, say), that is logged and it is
  not started: the collector polls on without its page, and `status.json` is
  still written.

  No httpd module of its own is loaded, so it serves no file and no directory.
  httpd answers each request in a process of its own and logs its errors to
  the logger; a request that raises gets 500 and touches nothing else.
  """

  require Logger
  require Record

  alias Alavi.Live.Viewer
  alias Alavi.Status
  alias Alavi.Status.{CollectorPage, EndpointPage, HomePage, MeterPage, Snapshot}

  Record.defrecordp(:mod, Record.extract(:mod, from_lib: "inets/include/httpd.hrl"))

  @loopback {127, 0, 0, 1}
  @html ~c"text/html; charset=utf-8"
  @plain ~c"text/plain; charset=utf-8"
  @javascript ~c"text/javascript; charset=utf-8"
  @csp ~c"default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
  @form_csp ~c"default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
  @script_csp @csp ++ ~c"; script-src 'self'; connect-src 'self'"

  @typedoc """
  `allow`: the other machines that may ask; `status`: the `Alavi.Status` to read; `viewer`: the `Alavi.Live.Viewer`
  that holds the watches, of the meters of `pollers`; `root`: an existing
  directory, which httpd requires and never serves.
  """
  @type option ::
          {:port, :inet.port_number()}
          | {:allow, [:inet.ip4_address()]}
          | {:status, GenServer.server()}
          | {:viewer, GenServer.name()}
          | {:pollers, Supervisor.supervisor()}
          | {:root, Path.t()}

  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  # contract: test/alavi/status/web_test.exs "start_link/1"
  @doc "Starts the server linked to the caller, or logs why it cannot and returns `:ignore`."
  @spec start_link([option()]) :: {:ok, pid()} | :ignore
  def start_link(opts) do
    port = Keyword.fetch!(opts, :port)

    case :inets.start(:httpd, config(opts, port), :stand_alone) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, reason} ->
        Logger.error(
          "alavi status: the status page cannot listen on #{:inet.ntoa(bind(opts))}:#{port} " <>
            "(#{inspect(reason)}); collecting goes on without it, and status.json is " <>
            "still written. Free the port or set another status.port, then restart."
        )

        :ignore
    end
  end

  defp config(opts, port) do
    root = opts |> Keyword.fetch!(:root) |> String.to_charlist()

    [
      port: port,
      bind_address: bind(opts),
      ipfamily: :inet,
      server_name: ~c"localhost",
      server_root: root,
      document_root: root,
      modules: [__MODULE__],
      server_tokens: :none,
      max_body_size: 1_024,
      logger: [error: :alavi_status],
      alavi_names: own_names(),
      alavi_allow: [@loopback | Keyword.fetch!(opts, :allow)],
      alavi_status: Keyword.fetch!(opts, :status),
      alavi_viewer: Keyword.fetch!(opts, :viewer),
      alavi_pollers: Keyword.fetch!(opts, :pollers),
      alavi_token: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    ]
  end

  # Browsers send a host name in lowercase.
  defp own_names do
    {:ok, name} = :inet.gethostname()
    name = name |> to_string() |> String.downcase()
    [name, name <> ".local"]
  end

  defp bind(opts), do: if(Keyword.fetch!(opts, :allow) == [], do: @loopback, else: {0, 0, 0, 0})

  @doc false
  # httpd's module callback.
  @spec unquote(:do)(tuple()) :: {:proceed, [{:response, {:response, list(), binary()}}]}
  def unquote(:do)(
        mod(
          config_db: db,
          socket: socket,
          method: method,
          request_uri: uri,
          parsed_header: headers
        )
      ) do
    request = %{
      from: :inet.peername(socket),
      at: :inet.sockname(socket),
      method: to_string(method),
      path: to_string(uri),
      hosts: header(headers, ~c"host"),
      origins: header(headers, ~c"origin"),
      tokens: header(headers, ~c"x-alavi-token")
    }

    site = %{
      allow: :httpd_util.lookup(db, :alavi_allow),
      names: :httpd_util.lookup(db, :alavi_names),
      status: :httpd_util.lookup(db, :alavi_status),
      viewer: :httpd_util.lookup(db, :alavi_viewer),
      pollers: :httpd_util.lookup(db, :alavi_pollers),
      token: :httpd_util.lookup(db, :alavi_token)
    }

    {code, head, body} = respond(request, site)
    {:proceed, [response: {:response, [{:code, code} | head], body}]}
  end

  defp header(headers, name), do: for({^name, value} <- headers, do: to_string(value))

  defp respond(request, site) do
    with :ok <- allowed(request.from, site.allow),
         :ok <- host(request.hosts, request.at, site.names),
         {:ok, allowed, handle} <- route(request.path),
         :ok <- method(request.method, allowed),
         :ok <- asked_by_page(request, allowed, site.token),
         {:ok, type, body, csp} <- handle.(site) do
      answer(request.method, 200, type, body, "content-security-policy": csp)
    else
      {:error, code, message, extra} ->
        answer(request.method, code, @plain, message, [{:"content-security-policy", @csp} | extra])
    end
  end

  defp allowed({:ok, {address, _port}}, allow) do
    if address in allow,
      do: :ok,
      else:
        {:error, 403,
         "Refused: #{:inet.ntoa(address)} is not in this collector's status.allow setting.\n", []}
  end

  defp allowed({:error, _closed}, _allow), do: {:error, 403, "Refused.\n", []}

  defp host(hosts, {:ok, {address, port}}, own_names) do
    here = to_string(:inet.ntoa(address))
    names = if address == @loopback, do: [here, "localhost"], else: [here | own_names]

    if hosts in Enum.map(names, &["#{&1}:#{port}"]),
      do: :ok,
      else: {:error, 421, "Open this page as http://#{here}:#{port}/\n", []}
  end

  defp host(_hosts, {:error, _closed}, _own_names), do: {:error, 421, "Refused.\n", []}

  defp method(method, :get) when method in ["GET", "HEAD"], do: :ok
  defp method("POST", :post), do: :ok
  defp method(_method, :get), do: {:error, 405, "GET only.\n", [allow: ~c"GET, HEAD"]}
  defp method(_method, :post), do: {:error, 405, "POST only.\n", [allow: ~c"POST"]}

  # A page of another site can send a POST here, but not with this site's
  # origin, nor with the token, which it cannot read.
  defp asked_by_page(_request, :get, _token), do: :ok

  defp asked_by_page(%{hosts: [host], origins: origins, tokens: tokens}, :post, token) do
    if origins == ["http://" <> host] and match?([_], tokens) and
         :crypto.hash(:sha256, tokens) == :crypto.hash(:sha256, token),
       do: :ok,
       else:
         {:error, 403,
          "Refused: not asked by this collector's own page, or by one loaded before it " <>
            "last started. Reload the page.\n", []}
  end

  # The method a path takes, and what answers it.
  defp route("/"), do: home(nil)

  defp route("/?" <> query) do
    case :uri_string.dissect_query(query) do
      [{"q", words}] when is_binary(words) -> home(words)
      _other -> not_found()
    end
  end

  defp route(path), do: path |> String.split("/") |> page()

  defp home(query) do
    render = &{:ok, @html, HomePage.render(&1, query, DateTime.utc_now()), @form_csp}
    {:ok, :get, &shown(&1, render)}
  end

  defp page(["", "collector"]),
    do:
      {:ok, :get, &shown(&1, fn s -> {:ok, @html, CollectorPage.render(s, @refresh_s), @csp} end)}

  defp page(["", "status.json"]),
    do:
      {:ok, :get, &shown(&1, fn s -> {:ok, ~c"application/json", Snapshot.to_json(s), @csp} end)}

  defp page(["", "live.js"]),
    do: {:ok, :get, fn _site -> {:ok, @javascript, MeterPage.script(), @csp} end}

  defp page(["", "endpoint", n]),
    do: numbered([n], :get, fn site, [n] -> shown(site, &endpoint(&1, n)) end)

  defp page(["", "endpoint", n, "meter", unit]),
    do:
      numbered([n, unit], :get, fn site, [n, unit] -> shown(site, &meter(&1, n, unit, site)) end)

  defp page(["", "endpoint", n, "meter", unit, "watch"]),
    do:
      numbered([n, unit], :post, fn site, [n, unit] -> shown(site, &watch(&1, n, unit, site)) end)

  defp page(["", "watch", id]), do: {:ok, :get, &look(&1, id)}
  defp page(["", "watch", id, "stop"]), do: {:ok, :post, &stop(&1, id)}
  defp page(_path), do: not_found()

  defp numbered(texts, method, handle) do
    if Enum.all?(texts, &(&1 =~ ~r/\A[1-9][0-9]{0,5}\z/)),
      do: {:ok, method, &handle.(&1, Enum.map(texts, fn text -> String.to_integer(text) end))},
      else: not_found()
  end

  defp endpoint(snapshot, n) do
    case EndpointPage.render(snapshot, n, @refresh_s) do
      {:ok, body} -> {:ok, @html, body, @csp}
      :error -> not_found()
    end
  end

  defp meter(snapshot, n, unit, site) do
    case MeterPage.render(snapshot, n, unit, site.token) do
      {:ok, body} -> {:ok, @html, body, @script_csp}
      :error -> not_found()
    end
  end

  defp watch(snapshot, n, unit, site) do
    with {:ok, e, m} <- MeterPage.find(snapshot, n, unit),
         {:ok, id} <- Viewer.watch(site.viewer, site.pollers, {e.host, e.port}, {unit, m.profile}) do
      {:ok, @plain, id, @csp}
    else
      :error -> not_found()
      {:error, reason} -> {:error, 409, MeterPage.refused(reason), []}
    end
  end

  defp look(site, id) do
    answering(fn ->
      case Viewer.look(site.viewer, site.pollers, id) do
        {:ok, look} ->
          {:ok, ~c"application/json", look |> MeterPage.look() |> JSON.encode!(), @csp}

        :error ->
          not_found()
      end
    end)
  end

  defp stop(site, id) do
    answering(fn ->
      case Viewer.stop(site.viewer, site.pollers, id) do
        :ok -> {:ok, @plain, "Stopped.\n", @csp}
        :error -> not_found()
      end
    end)
  end

  defp not_found,
    do:
      {:error, 404,
       "Not found: the home page is at /, endpoint n's page at /endpoint/<n>, " <>
         "and the data at /status.json\n", []}

  defp shown(site, render), do: answering(fn -> site.status |> Status.read() |> render.() end)

  # The status or the viewer may be restarting; the request is answered either way.
  defp answering(answer) do
    answer.()
  catch
    :exit, _reason ->
      {:error, 503, "The collector's status is not answering; try again shortly.\n", []}
  end

  defp answer(method, code, type, body, extra) do
    head = [
      content_type: type,
      content_length: Integer.to_charlist(byte_size(body)),
      cache_control: ~c"no-store",
      "x-content-type-options": ~c"nosniff",
      "referrer-policy": ~c"no-referrer"
    ]

    {code, head ++ extra, if(method == "HEAD", do: "", else: body)}
  end
end

defmodule ValidEmailTest do
  use ExUnit.Case, async: true

  alias ValidEmail.Error

  # Answers requests from a list of replies, and tells the test what was asked and how long it waited.
  defp client(replies, options \\ []) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> replies end)

    plug = fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:request, conn.method, conn.request_path, conn.query_params, body, conn.req_headers})

      case Agent.get_and_update(agent, fn [reply | rest] -> {reply, rest} end) do
        {:down, reason} ->
          Req.Test.transport_error(conn, reason)

        {status, body} ->
          reply(conn, status, body, [])

        {status, body, headers} ->
          reply(conn, status, body, headers)
      end
    end

    defaults = [sleep: &send(test, {:slept, &1}), req_options: [plug: plug]]
    ValidEmail.new("secret-key", Keyword.merge(defaults, options))
  end

  defp reply(conn, status, body, headers) do
    body = if is_binary(body), do: body, else: Jason.encode!(body)
    headers = Map.new([{"content-type", "application/json"} | headers])
    conn = Enum.reduce(headers, conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
    Plug.Conn.send_resp(conn, status, body)
  end

  @good %{"State" => "Deliverable", "IsValid" => true, "Score" => 95, "RetryAfterSeconds" => nil}
  @slow %{"State" => "Unknown", "IsValid" => false, "Score" => 0, "RetryAfterSeconds" => 60}

  test "returns the answer and sends the address, the key and the version" do
    assert {:ok, @good} = ValidEmail.verify(client([{200, @good}]), " a+b@example.com ")

    assert_received {:request, "GET", "/", %{"email" => "a+b@example.com", "token" => "secret-key"}, "",
                     headers}

    assert {"user-agent", "validemail-elixir/0.1.0"} in headers
  end

  test "asks again when the result is not final" do
    assert {:ok, @good} = ValidEmail.verify(client([{200, @slow}, {200, @good}]), "a@example.com")
    assert_received {:slept, 60}
  end

  test "stops when the total wait is used up, and never waits with 0" do
    assert {:ok, @slow} = ValidEmail.verify(client(List.duplicate({200, @slow}, 3)), "a@example.com")
    assert_received {:slept, 60}
    assert_received {:slept, 60}
    refute_received {:slept, _}

    assert {:ok, @slow} = ValidEmail.verify(client([{200, @slow}]), "a@example.com", max_wait: 0)
    refute_received {:slept, _}
  end

  test "waits out a rate limit, and reports it when it may not wait" do
    limited = {429, "", [{"retry-after", "7"}]}
    assert {:ok, @good} = ValidEmail.verify(client([limited, {200, @good}]), "a@example.com")
    assert_received {:slept, 7.0}

    assert {:error, %Error{code: :rate_limited, status: 429}} =
             ValidEmail.verify(client([limited]), "a@example.com", max_wait: 0)
  end

  test "asks again after a passing internal error, twice at most" do
    passing = {400, Jason.encode!("An error occurred, please try again")}
    assert {:ok, @good} = ValidEmail.verify(client([passing, passing, {200, @good}]), "a@example.com")

    assert {:error, %Error{code: :api_error, details: "An error occurred, please try again"}} =
             ValidEmail.verify(client([passing, passing, passing]), "a@example.com")
  end

  test "explains errors" do
    for {status, body, code} <- [
          {401, "Unauthorized", :invalid_api_key},
          {402, %{"message" => "No credits", "buyUrl" => "https://validemail.net/buy"}, :no_credits},
          {403, "Account inactive", :account_inactive},
          {403, "<html>Forbidden</html>", :api_error},
          {404, %{"error" => "Bulk list not found"}, :list_not_found},
          {400, %{"error" => "Results are not ready"}, :results_not_ready},
          {409, "", :too_many_lists},
          {500, %{"state" => "not_started", "bulkId" => 5}, :list_not_started},
          {302, "", :api_error},
          {200, "<html>", :api_error}
        ] do
      assert {:error, %Error{code: ^code} = error} =
               ValidEmail.verify(client([{status, body}]), "a@example.com")

      refute Exception.message(error) =~ "secret-key"
      refute (error.details || "") =~ "<"
      if code == :no_credits, do: assert(error.buy_url == "https://validemail.net/buy")
      if code == :list_not_started, do: assert(error.bulk_id == 5)
    end
  end

  test "reports a lost connection and a timeout" do
    assert {:error, %Error{code: :timeout}} = ValidEmail.verify(client([{:down, :timeout}]), "a@example.com")

    assert {:error, %Error{code: :network_error}} =
             ValidEmail.verify(client([{:down, :econnrefused}]), "a@example.com")
  end

  test "keeps the key out of inspect" do
    refute inspect(client([])) =~ "secret-key"
  end

  test "refuses wrong arguments" do
    assert_raise ArgumentError, fn -> ValidEmail.new(" ") end
    assert_raise ArgumentError, fn -> ValidEmail.new(nil) end
    assert_raise ArgumentError, fn -> ValidEmail.new("k", max_wait: -1) end
    assert_raise ArgumentError, fn -> ValidEmail.new("k", timeout: 0) end
    assert_raise ArgumentError, fn -> ValidEmail.verify(client([]), " ") end
    assert_raise ArgumentError, fn -> ValidEmail.submit_list(client([]), [], "name") end
    assert_raise ArgumentError, fn -> ValidEmail.submit_list(client([]), ["a@example.com"], "") end
    assert_raise ArgumentError, fn -> ValidEmail.submit_list(client([]), "a@example.com", "name") end

    many = List.duplicate("a@example.com", 40_001)
    assert_raise ArgumentError, fn -> ValidEmail.submit_list(client([]), many, "name") end
  end

  test "reads the balance" do
    assert {:ok, 0} = ValidEmail.get_balance(client([{200, %{"balance" => 0}}]))
  end

  test "submits a list once, even when the connection is lost" do
    client = client([{200, %{"bulkId" => 12}}])
    assert {:ok, 12} = ValidEmail.submit_list(client, ["a@example.com ", "", "b\xFF@example.com"], "October")
    assert_received {:request, "POST", "/v1/bulk", query, body, _}
    assert query == %{}

    assert Jason.decode!(body) == %{
             "key" => "secret-key",
             "listName" => "October",
             "emails" => ["a@example.com", "b\uFFFD@example.com"]
           }

    lost = client([{:down, :closed}])
    assert {:error, %Error{code: :network_error}} = ValidEmail.submit_list(lost, ["a@example.com"], "October")
    assert_received {:request, "POST", _, _, _, _}
    refute_received {:request, _, _, _, _, _}
  end

  test "waits for a list, through a short outage, and reports progress" do
    running = {200, %{"state" => "processing", "processed" => 1, "total" => 2}}
    done = {200, %{"state" => "completed", "processed" => 2, "total" => 2}}
    test = self()

    assert {:ok, %{"state" => "completed"}} =
             ValidEmail.wait_for_list(client([running, {:down, :closed}, {503, ""}, done]), 12,
               on_progress: &send(test, {:progress, &1["processed"]})
             )

    assert_received {:progress, 1}
    assert_received {:progress, 2}
  end

  test "stops waiting for a list that cannot finish, or for too long" do
    paused = {200, %{"state" => "paused", "message" => "Out of credits"}}

    assert {:error, %Error{code: :list_stopped, details: "paused", message: "Out of credits"}} =
             ValidEmail.wait_for_list(client([paused]), 12)

    running = {200, %{"state" => "processing"}}

    assert {:error, %Error{code: :timeout, bulk_id: 12}} =
             ValidEmail.wait_for_list(client([running, running]), 12, max_wait: 30)

    down = List.duplicate({:down, :closed}, 6)
    assert {:error, %Error{code: :network_error}} = ValidEmail.wait_for_list(client(down), 12)
    assert {:error, %Error{code: :invalid_api_key}} = ValidEmail.wait_for_list(client([{401, ""}]), 12)
  end

  test "reads the results" do
    csv = "\uFEFFEmail,State,Score\r\n\"a,b@example.com\",Deliverable,95\r\nc@example.com,Unknown,0\r\n"
    client = client([{200, csv, [{"content-type", "text/csv"}]}])

    assert {:ok, [first, %{"State" => "Unknown"}]} = ValidEmail.get_list_results(client, 12)
    assert first == %{"Email" => "a,b@example.com", "State" => "Deliverable", "Score" => "95"}
  end
end

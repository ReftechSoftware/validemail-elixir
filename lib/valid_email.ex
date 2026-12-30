defmodule ValidEmail do
  @moduledoc """
  Client for the [ValidEmail](https://validemail.net) email verification API. Use it on a server only.

      client = ValidEmail.new(System.fetch_env!("VALIDEMAIL_API_KEY"))
      {:ok, result} = ValidEmail.verify(client, "someone@example.com")
      result["State"]

  Every call returns `{:ok, value}` or `{:error, %ValidEmail.Error{}}`. A wrong argument raises an
  `ArgumentError`.
  """

  alias ValidEmail.Error

  @version Mix.Project.config()[:version]
  @ready ~w(completed refining)
  @stopped ~w(paused failed cancelled not_started)

  @derive {Inspect, only: [:max_wait, :timeout]}
  @enforce_keys [:api_key, :max_wait, :timeout, :base_url]
  defstruct [:api_key, :max_wait, :timeout, :base_url, sleep: &__MODULE__.pause/1, req_options: []]

  @type t :: %__MODULE__{}

  @doc """
  Creates a client. `inspect/1` does not show the API key.

    * `:max_wait` - longest total wait per call in seconds, for slow mail servers and rate limits;
      0 never waits. Default: 150
    * `:timeout` - time limit for connecting and for each wait for data, in seconds. Default: 60
    * `:req_options` - extra options for `Req`, for example a `:plug` in your tests
  """
  @spec new(String.t(), keyword()) :: t()
  def new(api_key, options \\ []) do
    options =
      Keyword.validate!(options,
        max_wait: 150,
        timeout: 60,
        base_url: "https://api.validemail.net",
        sleep: &__MODULE__.pause/1,
        req_options: []
      )

    api_key = text(api_key)
    if api_key == "", do: raise(ArgumentError, "an API key is required")
    timeout = options[:timeout]
    unless is_number(timeout) and timeout > 0, do: raise(ArgumentError, ":timeout must be more than 0")

    %__MODULE__{
      api_key: api_key,
      max_wait: check_wait(options[:max_wait]),
      timeout: timeout,
      base_url: String.trim_trailing(options[:base_url], "/"),
      sleep: options[:sleep],
      req_options: options[:req_options]
    }
  end

  @doc """
  Checks one address and returns the API's answer as a map with string keys.

  Costs 1 credit; asking again about an unfinished address is free. `:max_wait` replaces the client's own.
  """
  @spec verify(t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def verify(%__MODULE__{} = client, email, options \\ []) do
    options = Keyword.validate!(options, max_wait: client.max_wait)
    email = text(email)
    if email == "", do: raise(ArgumentError, "an email address is required")
    verify_until(client, email, check_wait(options[:max_wait]))
  end

  defp verify_until(client, email, left) do
    case json(client, :get, "/", [email: email, token: client.api_key], "State", left) do
      {{:ok, result}, left} ->
        seconds = number(result["RetryAfterSeconds"])

        with true <- result["State"] == "Unknown" and seconds > 0,
             {:ok, left} <- wait(client, seconds, left) do
          verify_until(client, email, left)
        else
          _ -> {:ok, result}
        end

      {error, _left} ->
        error
    end
  end

  @doc "Returns the number of credits left. Free."
  @spec get_balance(t()) :: {:ok, number()} | {:error, Error.t()}
  def get_balance(%__MODULE__{} = client) do
    with {:ok, body} <- call(client, :get, "/balance", [token: client.api_key], "balance") do
      {:ok, body["balance"]}
    end
  end

  @doc """
  Submits up to 40,000 addresses and returns the list's id. Costs 1 credit for each address checked.

  It is never sent again by itself after a lost connection, because the list may have arrived.
  """
  @spec submit_list(t(), Enumerable.t(), String.t()) :: {:ok, term()} | {:error, Error.t()}
  def submit_list(%__MODULE__{} = client, emails, name) do
    if is_binary(emails), do: raise(ArgumentError, "emails must be a list of addresses")
    addresses = emails |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))
    name = text(name)
    if addresses == [], do: raise(ArgumentError, "at least one email address is required")
    if length(addresses) > 40_000, do: raise(ArgumentError, "a list can hold 40,000 addresses at most")
    if name == "", do: raise(ArgumentError, "a list name is required")

    fields = %{key: client.api_key, listName: name, emails: addresses}

    with {:ok, body} <- call(client, :post, "/v1/bulk", fields, "bulkId") do
      {:ok, body["bulkId"]}
    end
  end

  @doc ~S'Returns a map with `"state"`, `"message"`, `"processed"` and `"total"`. Free.'
  @spec get_list_status(t(), term()) :: {:ok, map()} | {:error, Error.t()}
  def get_list_status(%__MODULE__{} = client, bulk_id) do
    call(client, :get, "/v1/bulk/status", [id: bulk_id, key: client.api_key], "state")
  end

  @doc """
  Waits until the results are ready and returns the last status. Meant for a script or a background job,
  not for a web request.

  Returns the error `:list_stopped` if the list cannot finish by itself, for example when the credits run
  out, and `:timeout` after `:max_wait` seconds. A short outage is waited out: it gives up after six failed
  requests in a row.

    * `:poll_seconds` - time between two requests. Default: 30
    * `:max_wait` - longest total wait in seconds. Default: `:infinity`
    * `:on_progress` - a function called with every status
  """
  @spec wait_for_list(t(), term(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def wait_for_list(%__MODULE__{} = client, bulk_id, options \\ []) do
    options = Keyword.validate!(options, poll_seconds: 30, max_wait: :infinity, on_progress: fn _ -> :ok end)
    poll = options[:poll_seconds]
    unless is_number(poll) and poll >= 1, do: raise(ArgumentError, ":poll_seconds must be 1 or more")
    left = if options[:max_wait] == :infinity, do: :infinity, else: check_wait(options[:max_wait])
    poll_list(client, bulk_id, poll, options[:on_progress], left, 0)
  end

  defp poll_list(client, bulk_id, poll, on_progress, left, failures) do
    case get_list_status(client, bulk_id) do
      {:ok, status} ->
        on_progress.(status)
        state = status["state"]

        cond do
          state in @ready ->
            {:ok, status}

          state in @stopped ->
            message = if status["message"] in [nil, ""], do: "The list is #{state}", else: status["message"]
            {:error, %Error{message: message, code: :list_stopped, details: state, bulk_id: bulk_id}}

          true ->
            case wait(client, poll, left) do
              {:ok, left} ->
                poll_list(client, bulk_id, poll, on_progress, left, 0)

              :over ->
                {:error, %Error{message: "The list is not finished yet", code: :timeout, bulk_id: bulk_id}}
            end
        end

      {:error, error} ->
        with true <- error.code in [:network_error, :timeout] or (error.status || 0) >= 500,
             true <- failures < 5,
             {:ok, left} <- wait(client, poll, left) do
          poll_list(client, bulk_id, poll, on_progress, left, failures + 1)
        else
          _ -> {:error, error}
        end
    end
  end

  @doc "Returns the results as CSV text. Free."
  @spec download_list(t(), term()) :: {:ok, String.t()} | {:error, Error.t()}
  def download_list(%__MODULE__{} = client, bulk_id) do
    fields = [id: bulk_id, key: client.api_key]

    case request(client, :get, "/v1/bulk/downloadcsv", fields, client.max_wait) do
      {{:ok, response}, _left} ->
        type = response |> Req.Response.get_header("content-type") |> Enum.join()

        if response.status == 200 and type =~ "csv",
          do: {:ok, body_text(response)},
          else: {:error, to_error(response)}

      {error, _left} ->
        error
    end
  end

  @doc "Returns the results as one map per address, with the CSV's column names. Every value is a string."
  @spec get_list_results(t(), term()) :: {:ok, [map()]} | {:error, Error.t()}
  def get_list_results(%__MODULE__{} = client, bulk_id) do
    with {:ok, csv} <- download_list(client, bulk_id) do
      case NimbleCSV.RFC4180.parse_string(csv, skip_headers: false) do
        [] -> {:ok, []}
        [columns | rows] -> {:ok, Enum.map(rows, &Map.new(Enum.zip(columns, &1)))}
      end
    end
  end

  @doc false
  def pause(seconds), do: Process.sleep(ceil(seconds * 1000))

  # Returns the wait that is left, or :over when it would go over the total allowed.
  defp wait(client, seconds, :infinity) do
    client.sleep.(seconds)
    {:ok, :infinity}
  end

  defp wait(_client, seconds, left) when seconds > left, do: :over

  defp wait(client, seconds, left) do
    client.sleep.(seconds)
    {:ok, left - seconds}
  end

  defp check_wait(seconds) when is_number(seconds) and seconds >= 0, do: seconds
  defp check_wait(_), do: raise(ArgumentError, ":max_wait must be 0 or more")

  defp call(client, method, path, fields, expected) do
    {result, _left} = json(client, method, path, fields, expected, client.max_wait)
    result
  end

  defp json(client, method, path, fields, expected, left) do
    with {{:ok, response}, left} <- request(client, method, path, fields, left) do
      body = parse(response)

      if response.status == 200 and body[expected] != nil,
        do: {{:ok, body}, left},
        else: {{:error, to_error(response)}, left}
    end
  end

  defp request(client, method, path, fields, left, failures \\ 0) do
    with {:ok, response} <- deliver(client, method, path, fields) do
      # The second case is the API's answer to a passing internal error. Asking again is free.
      again =
        cond do
          response.status == 429 ->
            {retry_after(response), failures}

          method == :get and response.status == 400 and failures < 2 and passing?(response) ->
            {1, failures + 1}

          true ->
            nil
        end

      with {seconds, failures} <- again,
           {:ok, left} <- wait(client, seconds, left) do
        request(client, method, path, fields, left, failures)
      else
        _ -> {{:ok, response}, left}
      end
    else
      {:error, error} -> {{:error, error}, left}
    end
  end

  defp passing?(response), do: body_text(response) =~ ~r/please try again/i

  defp retry_after(response) do
    response |> Req.Response.get_header("retry-after") |> List.first() |> number() |> max(1)
  end

  # A redirect is not followed, so the key stays with ValidEmail. Req's own retries are off, because a list
  # must never be sent twice.
  defp deliver(client, method, path, fields) do
    milliseconds = ceil(client.timeout * 1000)
    data = if method == :post, do: [json: fields], else: [params: fields]

    [
      method: method,
      url: client.base_url <> path,
      headers: [accept: "application/json", user_agent: "validemail-elixir/#{@version}"],
      receive_timeout: milliseconds,
      connect_options: [timeout: milliseconds],
      retry: false,
      redirect: false,
      decode_body: false
    ]
    |> Keyword.merge(data)
    |> Keyword.merge(client.req_options)
    |> Req.request()
    |> case do
      {:ok, response} ->
        {:ok, response}

      {:error, %{reason: :timeout}} ->
        message = "ValidEmail did not answer within #{client.timeout} seconds"
        {:error, %Error{message: message, code: :timeout}}

      {:error, error} ->
        details = inspect(error.__struct__)
        {:error, %Error{message: "Could not reach ValidEmail", code: :network_error, details: details}}
    end
  end

  # An address that is not valid UTF-8 cannot be right, and must not make the whole list fail.
  defp text(value), do: value |> to_string() |> scrub() |> String.trim()

  defp scrub(value) do
    if String.valid?(value) do
      value
    else
      value
      |> String.chunk(:valid)
      |> Enum.map_join(&if(String.valid?(&1), do: &1, else: "\uFFFD"))
    end
  end

  defp body_text(response), do: response.body |> to_string() |> scrub() |> String.replace_prefix("\uFEFF", "")

  defp parse(response) do
    case Jason.decode(body_text(response)) do
      {:ok, %{} = body} -> body
      # Some of the API's plain messages arrive as a JSON string.
      {:ok, body} when is_binary(body) -> %{"message" => body}
      _ -> %{}
    end
  end

  defp number(value) when is_number(value), do: value

  defp number(value) when is_binary(value) do
    case Float.parse(value) do
      {number, _} -> number
      :error -> 0
    end
  end

  defp number(_), do: 0

  defp to_error(response) do
    body = parse(response)
    answer = body["message"] || body["error"] || if(body == %{}, do: body_text(response), else: "")
    answer = if is_binary(answer), do: String.trim(answer), else: inspect(answer)
    # An HTML error page from a proxy is of no use to the caller.
    details = if answer != "" and not String.starts_with?(answer, "<"), do: String.slice(answer, 0, 300)
    {code, message} = explain(response.status, String.downcase(details || ""), body)

    %Error{
      message: message,
      code: code,
      status: response.status,
      details: details,
      buy_url: body["buyUrl"],
      bulk_id: body["bulkId"]
    }
  end

  defp explain(status, says, body) do
    cond do
      status == 401 ->
        {:invalid_api_key, "The ValidEmail API key is not valid"}

      status == 402 ->
        {:no_credits, "Your ValidEmail account does not have enough credits"}

      # A firewall also answers 403.
      status == 403 and says =~ "inactive" ->
        {:account_inactive, "Your ValidEmail account is not active"}

      status == 429 ->
        {:rate_limited, "ValidEmail rate limit reached"}

      status == 404 and says =~ "bulk list" ->
        {:list_not_found, "This account has no such list"}

      status == 400 and says =~ "results are not ready" ->
        {:results_not_ready, "The results are not ready yet"}

      status == 409 ->
        {:too_many_lists, "Too many lists are being processed. Wait for one to finish"}

      body["state"] == "not_started" ->
        {:list_not_started,
         "The list was stored but did not start. Start it from the dashboard; do not submit it again"}

      true ->
        {:api_error, "ValidEmail could not answer (HTTP #{status})"}
    end
  end
end

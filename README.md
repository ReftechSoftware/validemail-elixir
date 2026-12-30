# ValidEmail for Elixir

The official Elixir client for the [ValidEmail](https://validemail.net) email verification API. It checks whether an email address can receive mail, without sending an email to it.

- Check one address, or a list of up to 40,000
- Waits for slow mail servers and rate limits for you
- Built on [Req](https://hex.pm/packages/req)

## Install

Add it to `mix.exs`. Needs Elixir 1.15 or newer.

```elixir
{:validemail_client, "~> 0.1.0"}
```

## Check one address

Create an account at [validemail.net](https://validemail.net) and copy your API key. New accounts get 10 free credits.

```elixir
client = ValidEmail.new(System.fetch_env!("VALIDEMAIL_API_KEY"))

case ValidEmail.verify(client, "someone@example.com") do
  {:ok, %{"State" => state}} when state in ["Not Deliverable", "INVALID EMAIL FORMAT"] ->
    IO.puts("The address cannot receive mail. Ask for another one.")

  {:ok, %{"State" => "Deliverable", "IsValid" => true, "Score" => score}} when score >= 80 ->
    IO.puts("Safe to send.")

  {:ok, _not_certain} ->
    # No final answer yet, or a lower score, for example because the
    # domain accepts every address. Do not treat it as a bad address.
    IO.puts("Not certain.")

  {:error, error} ->
    # The check failed. This says nothing about the address.
    IO.puts(Exception.message(error))
end
```

Use it on your server only. In an app you give to others, anyone could read your API key.

`verify/3` returns the API's answer as a map with string keys. Every field is explained in the [API reference](https://validemail.net/Docs/response-guide).

## On a sign-up form

Some mail servers do not answer at once. `verify/3` then waits and asks again, for up to 150 seconds in total. Asking again does not use another credit.

A visitor should not wait that long. Set the wait to 0 and a shorter time limit, and refuse an address only when the answer is certain:

```elixir
def refuse_email?(email) do
  client = ValidEmail.new(System.fetch_env!("VALIDEMAIL_API_KEY"), max_wait: 0, timeout: 15)

  case ValidEmail.verify(client, email) do
    {:ok, %{"State" => state}} -> state in ["Not Deliverable", "INVALID EMAIL FORMAT"]
    {:error, _error} -> false
  end
end
```

A single request can still take about 10 seconds. Check the format first, and call this once when the form is sent, not on every key press: each check costs a credit.

## Check a list

```elixir
{:ok, bulk_id} = ValidEmail.submit_list(client, ["a@example.com", "b@example.com"], "October signups")

{:ok, _status} =
  ValidEmail.wait_for_list(client, bulk_id,
    on_progress: fn status -> IO.puts("#{status["processed"]} of #{status["total"]}") end
  )

{:ok, rows} = ValidEmail.get_list_results(client, bulk_id)
for row <- rows, do: IO.puts("#{row["Email"]} #{row["State"]} #{row["Score"]}")
```

`wait_for_list/3` can take minutes or longer, so run it in a script or a background job, not in a web request.

Each address checked costs 1 credit. Keep the `bulk_id`: you can come back for the results later. Every value in a row is a string. `ValidEmail.download_list(client, bulk_id)` returns the same results as CSV text.

If the connection is lost while a list is being submitted, the client does not send it again, because it may have arrived. Look in your dashboard before you retry.

## Credits

One check costs 1 credit. Reading your balance is free:

```elixir
{:ok, credits} = ValidEmail.get_balance(client)
```

## Errors

A failed request returns `{:error, %ValidEmail.Error{}}` with a `code`:

| Code | Meaning |
|---|---|
| `:invalid_api_key` | The API key is not valid |
| `:no_credits` | Not enough credits. `error.buy_url` may hold the checkout link |
| `:account_inactive` | The account is not active |
| `:rate_limited` | Too many requests, and the allowed wait is over |
| `:timeout` | No answer in time |
| `:network_error` | ValidEmail could not be reached |
| `:list_stopped` | The list cannot finish by itself. `error.details` says why, such as `"paused"` when the credits ran out |
| `:list_not_started` | The list was stored but did not start. Start it from the dashboard; do not submit it again |
| `:list_not_found` | This account has no such list |
| `:results_not_ready` | The list is still being checked |
| `:too_many_lists` | Wait for another list to finish first |
| `:api_error` | Any other answer. See `error.status` and `error.details` |

Error messages never contain your API key.

## In your tests

Pass a `:plug` to answer without the network and without spending credits. Your project needs `plug` for this:

```elixir
answer = fn conn -> Req.Test.json(conn, %{"State" => "Not Deliverable", "IsValid" => false, "Score" => 0}) end
client = ValidEmail.new("test", req_options: [plug: answer])
```

## Support

info@validemail.net

## License

MIT

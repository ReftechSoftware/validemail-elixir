defmodule ValidEmail.Error do
  @moduledoc """
  A failed request. `code` says what went wrong; the message never holds the API key.

  The codes are listed in the README.
  """

  defexception [:message, :code, :status, :details, :buy_url, :bulk_id]

  @type t :: %__MODULE__{
          message: String.t(),
          code: atom(),
          status: pos_integer() | nil,
          details: String.t() | nil,
          buy_url: String.t() | nil,
          bulk_id: term()
        }
end

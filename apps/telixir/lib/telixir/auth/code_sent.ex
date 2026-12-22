defmodule Telixir.Auth.CodeSent do
  @moduledoc """
  A login code is on its way: pass this to `Telixir.Auth.sign_in/4`. `type` says how the code was
  sent (`:app`, `:sms`, `:call`, ...), and `length` how many digits it has (`nil` when the
  type has no code to type, such as `:set_up_email`). `inspect/1` hides the phone number.
  """

  @derive {Inspect, except: [:phone]}
  @enforce_keys [:phone, :phone_code_hash, :type]
  defstruct [:phone, :phone_code_hash, :type, :length, :timeout]

  @type t :: %__MODULE__{
          phone: String.t(),
          phone_code_hash: String.t(),
          type: atom(),
          length: pos_integer() | nil,
          timeout: pos_integer() | nil
        }

  @types %{
    "auth.sentCodeTypeApp": :app,
    "auth.sentCodeTypeSms": :sms,
    "auth.sentCodeTypeCall": :call,
    "auth.sentCodeTypeFlashCall": :flash_call,
    "auth.sentCodeTypeMissedCall": :missed_call,
    "auth.sentCodeTypeEmailCode": :email,
    "auth.sentCodeTypeFragmentSms": :fragment_sms,
    "auth.sentCodeTypeFirebaseSms": :firebase_sms,
    "auth.sentCodeTypeSetUpEmailRequired": :set_up_email
  }

  @doc "Builds it from the phone and a TL `auth.sentCode`."
  @spec from_tl(String.t(), map()) :: t()
  def from_tl(phone, %{_: :"auth.sentCode"} = sent) do
    %__MODULE__{
      phone: phone,
      phone_code_hash: sent.phone_code_hash,
      type: Map.get(@types, sent.type._, :other),
      length: Map.get(sent.type, :length),
      timeout: sent.timeout
    }
  end
end

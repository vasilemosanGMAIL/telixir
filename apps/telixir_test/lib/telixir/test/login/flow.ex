defmodule Telixir.Test.Login.Flow do
  @moduledoc """
  The prompts of `mix telixir.login`, through a Mix shell: the QR code to scan, or the phone
  number, the code Telegram sends and the 2FA password (hidden where the terminal allows).
  Nothing typed is kept or printed.
  """

  alias Telixir.Test.QR

  @doc "Whether `method` can be used here: a QR code needs the optional EQRCode."
  @spec check(:qr | :phone) :: :ok | {:error, String.t()}
  def check(:phone), do: :ok

  def check(:qr) do
    if QR.available?(),
      do: :ok,
      else: {:error, "QR login needs the optional :eqrcode dependency; add it, or use --phone"}
  end

  @doc "Logs `client` in by QR code, drawn with `Telixir.Test.QR`."
  @spec qr(term(), module()) :: {:ok, Telixir.User.t()} | {:error, Telixir.Error.t()}
  def qr(client, shell) do
    shell.info("Scan this in Telegram on your phone: Settings → Devices → Link Desktop Device")

    result =
      Telixir.qr_login(client,
        qr: &show(shell, &1),
        password: &password(shell, "2FA password (hint: #{&1}): "),
        timeout: 180_000
      )

    # The password callback above answers 2FA, so it never comes back unanswered.
    case result do
      {:password_required, _hint} -> {:error, "the 2FA password wasn't asked for"}
      other -> other
    end
  end

  defp show(shell, %Telixir.Auth.QrCode{url: url}) do
    lines = QR.lines(url)
    Enum.each(lines, &shell.info/1)
    shell.info("(a new code follows every ~30 s until you scan one)")
  end

  @doc "Logs `client` in by phone number and code."
  @spec phone(term(), module()) ::
          {:ok, Telixir.User.t()} | {:error, Telixir.Error.t() | String.t()}
  def phone(client, shell) do
    phone = prompt(shell, "Phone number, international format (+...): ")

    with {:ok, sent} <- Telixir.Auth.send_code(client, phone) do
      code = prompt(shell, "Code from Telegram: ")

      case Telixir.Auth.sign_in(client, sent, code) do
        {:password_required, %{hint: hint}} ->
          Telixir.Auth.check_password(client, password(shell, "2FA password (hint: #{hint}): "))

        {:sign_up_required, _sent} ->
          {:error, "this number has no Telegram account; telixir_test never signs one up"}

        other ->
          other
      end
    end
  end

  defp prompt(shell, text) do
    answer = shell.prompt(text)
    String.trim(answer)
  end

  # Hidden where the terminal allows it.
  defp password(Mix.Shell.IO, text) do
    IO.write(text)

    case :io.get_password() do
      chars when is_list(chars) or is_binary(chars) ->
        IO.write("\n")
        typed = IO.chardata_to_string(chars)
        String.trim(typed)

      _unsupported ->
        prompt(Mix.Shell.IO, "(input will be visible) ")
    end
  end

  defp password(shell, text), do: prompt(shell, text)
end

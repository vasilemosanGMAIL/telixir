defmodule Telixir.Test.DeadlineTest do
  use Telixir.Test.Case,
    async: false,
    chat: "@listings_bot",
    account: :agent,
    pace: 0,
    timeout: 2_000,
    request_timeout: 150

  alias Telixir.Test.Chat
  alias Telixir.Test.Suite

  # Either the RPC wait or the shared deadline check can observe expiration first.
  @timeout_message ~r/no answer (?:in \d+ ms|before the request deadline)/

  setup do
    supervisor = start_supervised!({Task.Supervisor, []})
    %{tasks: supervisor}
  end

  test "an absent server response expires the inherited request deadline", context do
    fake = Suite.get(:agent)
    FakeTelegram.fail(fake.state, :"messages.sendMessage", [:no_answer])

    task = request(context, fn -> send!(context.chat, "silent") end)
    assert {:error, message} = Task.await(task, 2_000)
    assert message =~ @timeout_message
  end

  test "a media override survives beyond the default deadline", context do
    fake = Suite.get(:agent)
    ref = make_ref()
    FakeTelegram.fail(fake.state, :"messages.sendMedia", [{:hold, self(), ref}])
    file = {:binary, "photo", "override.jpg"}
    task = request(context, fn -> send_photos!(context.chat, [file], timeout: 2_000) end)
    assert_receive {:held, ^ref, server}

    try do
      task_ref = task.ref
      refute_receive {^task_ref, _result}, 250
      send(server, {:release, ref})
      assert {:ok, [%Telixir.Message{}]} = Task.await(task, 2_000)
      assert_reply(context.chat, "Got 1 file")
    after
      send(server, {:release, ref})
    end
  end

  test "a callback override survives beyond the default deadline", context do
    fake = Suite.get(:agent)
    send!(context.chat, "/create")
    reply = assert_reply(context.chat, "Choose the type")
    ref = make_ref()
    FakeTelegram.fail(fake.state, :"messages.getBotCallbackAnswer", [{:hold, self(), ref}])
    task = request(context, fn -> click!(reply, "House", timeout: 2_000) end)
    assert_receive {:held, ^ref, server}

    try do
      task_ref = task.ref
      refute_receive {^task_ref, _result}, 250
      send(server, {:release, ref})
      assert {:ok, %Telixir.CallbackAnswer{}} = Task.await(task, 2_000)
      assert_reply(context.chat, "Template for house")
      assert_reply(context.chat, "Fill in the form")
    after
      send(server, {:release, ref})
    end
  end

  test "multipart upload and publish share a single deadline", context do
    fake = Suite.get(:agent)
    upload = make_ref()
    publish = make_ref()
    FakeTelegram.fail(fake.state, :"upload.saveFilePart", [{:hold, self(), upload}])
    FakeTelegram.fail(fake.state, :"messages.sendMedia", [{:hold, self(), publish}])
    file = {:binary, String.duplicate("x", 1_048_577), "multipart.jpg"}
    task = request(context, fn -> send_photos!(context.chat, [file], timeout: 1_000) end)
    assert_receive {:held, ^upload, upload_server}

    try do
      task_ref = task.ref
      refute_receive {^task_ref, _result}, 600
      send(upload_server, {:release, upload})
      assert_receive {:held, ^publish, publish_server}

      try do
        assert {:error, message} = Task.await(task, 700)
        assert message =~ @timeout_message
      after
        send(publish_server, {:release, publish, :no_answer})
      end

      refute_reply(context.chat, timeout: 20)
      parts = for {:"upload.saveFilePart", request} <- FakeTelegram.requests(fake), do: request
      last = List.last(parts)
      uploaded = Enum.filter(parts, &(&1.file_id == last.file_id))
      assert length(uploaded) == 3
    after
      send(upload_server, {:release, upload})
    end
  end

  defp request(%{tasks: supervisor, chat: chat}, fun) do
    Task.Supervisor.async_nolink(supervisor, fn ->
      Process.put(Chat, chat)
      invoke(fun)
    end)
  end

  defp invoke(fun) do
    {:ok, fun.()}
  rescue
    error in ExUnit.AssertionError -> {:error, Exception.message(error)}
  end
end

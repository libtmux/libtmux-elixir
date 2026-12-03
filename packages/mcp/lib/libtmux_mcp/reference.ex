defmodule LibTmuxMcp.Reference do
  @moduledoc false

  alias LibTmux.Ref

  @lifetime_ms 60_000
  @token_bytes 54

  def issue(key, target, entity, %{id: id, server_instance: instance} = reference) do
    expires = System.monotonic_time(:millisecond) + @lifetime_ms
    signature = sign(key, target, entity, id, instance, expires)
    proof = <<expires::signed-64, signature::binary>>
    Map.put(reference, :token, Base.url_encode64(proof, padding: false))
  end

  def verify(
        key,
        target,
        entity,
        %{"id" => id, "server_instance" => instance, "token" => token} = ref
      )
      when map_size(ref) == 3 and byte_size(token) == @token_bytes do
    with {:ok, ref} <- Ref.new(entity, id, instance),
         {:ok, <<expires::signed-64, signature::binary-size(32)>>} <-
           Base.url_decode64(token, padding: false),
         true <- expires > System.monotonic_time(:millisecond),
         true <- :crypto.hash_equals(signature, sign(key, target, entity, id, instance, expires)) do
      {:ok, ref}
    else
      _ -> {:error, :invalid_reference}
    end
  end

  def verify(_, _, _, _), do: {:error, :invalid_reference}

  defp sign(key, target, entity, id, instance, expires) do
    message = :erlang.term_to_binary({target, entity, id, instance, expires})
    :crypto.mac(:hmac, :sha256, key, message)
  end
end

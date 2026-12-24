# Instagram + Evolution Hub: atualização de `expires_at` na reconexão

## Contexto do incidente
Quando um canal `Channel::Instagram` gerenciado pelo Evolution Hub expira (`expires_at <= Time.current`) e o operador refaz o fluxo OAuth no EvoHub, o Hub dispara o webhook `channel_connected` com `instagram_connection.access_token` e `instagram_connection.token_expires_at`.

Anteriormente, `EvolutionHub::ChannelConnectedHandler#mark_instagram_connected` atualizava `access_token`, mas não atualizava `expires_at`. Ao executar `channel.save!`, a validação `validates :access_token, presence: true` acionava o getter sobrescrito `Channel::Instagram#access_token` (`Instagram::RefreshOauthTokenService`), que retorna `nil` quando `expires_at` está expirado ou em branco — causando `ActiveRecord::RecordInvalid: Validation failed: Access token can't be blank` e impedindo `reauthorized!` e o broadcast de conexão.

## Correção aplicada
- Em `app/services/evolution_hub/channel_connected_handler.rb`:
  - `mark_instagram_connected` agora lê e aplica `token_expires_at` de `meta_connection` / `instagram_connection` via `parse_instagram_expires_at`.
  - `ensure_instagram_presence` garante fallback para `60.days.from_now` caso `expires_at` esteja ausente ou expirado.
- Em `spec/services/evolution_hub/channel_connected_handler_spec.rb`:
  - Adicionados testes cobrindo reconexão de canal Instagram com `expires_at` expirado (com e sem `token_expires_at` no payload), exercitando as validações reais do `Channel::Instagram`.

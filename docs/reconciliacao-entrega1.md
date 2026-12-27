# Reconciliação do CRM em 27/12/2026

A árvore parte de 98f9adb8 e incorpora o delta da base comum 2c5b01ba até 1000bcf1. A linha coordenada alterava 56 caminhos e a main sete, sem sobreposição. A incorporação local é uma aplicação do delta sem commit. Para integrar, revisar a árvore completa, inclusive arquivos novos e migrações. A ancestralidade da PR 68 não ficará registrada por uma aplicação de patch isolada. Evitar reaplicar o mesmo delta em outra PR.

## Critérios preservados

- A reconexão do Instagram continua atualizando expires_at quando há uma validade nova. O serviço e seu teste foram preservados da main.
- A atribuição comercial exige conversations.update e usa bloqueio da conversa. Uma repetição do mesmo agente é aceita. Outro agente recebe conflito. A ação não reabre conversas resolvidas.
- Publicação em base especializada requer autorização e base ativa no escopo correto. A recuperação é limitada aos artigos publicados e aos vínculos habilitados. O grafo continua condicionado à configuração apropriada.
- O módulo continua construindo a imagem no GHCR após CI. A promoção direta e o comando local que modificava o Coolify foram retirados. A consulta de saúde foi preservada.
- As migrações 20261210120000, 20261210140000 e 20261210160000 foram exercitadas com PostgreSQL local sobre o schema anterior. As três constavam no banco de produção na consulta de leitura. Não executar novamente de forma manual.

## Verificação

Usar PostgreSQL e Redis de teste exclusivos, sem acesso aos canais reais. Executar a suíte completa tanto na revisão base quanto na candidata, cada uma com banco separado. Comparar identificadores de falhas, além dos totais. Para repetir o recorte de regressão após preparar o ambiente de teste:

```sh
python3 -B -m unittest scripts.deploy.test_coolify_promote
RAILS_ENV=test bundle exec rspec spec/requests/api/v1/conversations/assignments_spec.rb \
  spec/services/evolution_hub/channel_connected_handler_spec.rb \
  spec/requests/api/v1/knowledge* spec/services/knowledge* spec/requests/knowledge_runtime*
```

As chamadas externas dos testes são simuladas. A homologação deve comprovar funcionamento real do conjunto CRM, Sidekiq, frontend, Processor e Runtime antes de qualquer promoção. Ver também docs/ENTREGA-1.md do agregador.

# План: исходящие вызовы `callAgentFunction` и функции в AG-UI

Спека: `docs/superpowers/specs/2026-12-16-a2ui-v10-functions-design.md`.
Статус: выполнено.

## Задачи

- [x] `a2ui-core.el`: добавить `call-sender` соединению и кэш
  `agent-calls` поверхности.
- [x] `a2ui-core.el`: `a2ui-call-agent-function` (keyword и позиционная
  формы), генерация `functionCallId`, pending-таблица, отправка конверта,
  разрешение `catalogId`/`args`.
- [x] `a2ui-core.el`: локальный вызов зарегистрированной функции; fallback
  неизвестного `@call` в `callAgentFunction` с кэшем, перерисовкой и
  `EXPRESSION_ERROR` при ошибке.
- [x] `a2ui-widgets.el`: `action.functionCall` у `Button` — локальная
  реализация или `callAgentFunction`.
- [x] `a2ui-transport-a2a.el`: AG-UI run с `forwardedProps` для
  `callAgentFunction` и `rendererFunctionResponse`, `response-sender` и
  `call-sender` для AG-UI и A2A, A2A DataPart-массив для function RPC.
- [x] `a2ui-transport-mcp.el`: `callAgentFunction` через
  `a2ui_call_function`, ответ через `a2ui_function_response`.
- [x] `test/a2ui-test.el`: ERT-тесты для конверта, pending/callback,
  локального вызова, fallback-кэша, `Button`, AG-UI, A2A и MCP.
- [x] Документация: README, docs/testing.md, дизайн-спека.

## Проверка

- [x] `./test/run-tests.sh` — 307 тестов, 0 unexpected.
- [x] `grep -c '^(ert-deftest' test/a2ui-test.el` — 307.
- [x] `byte-compile` с `byte-compile-error-on-warn t` — без предупреждений.
- [x] Удалить `.elc` после компиляции.

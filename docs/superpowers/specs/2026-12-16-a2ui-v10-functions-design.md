# Спецификация: исходящие вызовы `callAgentFunction` и функции в AG-UI

Дата: 2026-12-16.
Основание: A2UI v1.0 (`renderer_to_agent.json`, `agent_to_renderer.json`,
`common_types.json`), `agent_functions` и `a2ui_core` blueprints, текущее
состояние `a2ui.el` после P1-P8.

## 1. Цель

Закрыть два оставшихся пробела v1.0:

1. Исходящий `callAgentFunction` от клиента: публичный API, учёт ожидающих
   ответов `agentFunctionResponse`, отправка через A2A, MCP и AG-UI.
2. Функции в AG-UI: убрать `RENDERER_FUNCTION_UNAVAILABLE` для AG-UI,
   передавать исходящие вызовы и ответы через `forwardedProps`, принимать
   входящие `callRendererFunction` и `agentFunctionResponse` из событий
   треда (`ACTIVITY_SNAPSHOT` / `CUSTOM`).

## 2. Исходящий `callAgentFunction`

### 2.1 Конверт

```json
{
  "version": "1.0",
  "callAgentFunction": {
    "surfaceId": "s",
    "functionCallId": "call-...",
    "callFunction": {
      "@call": "lookupStock",
      "catalogId": "https://.../catalog.json",
      "args": {"sku": "A-1"}
    }
  }
}
```

- `surfaceId` и `functionCallId` обязательны; `functionCallId` уникален и
  генерируется клиентом (`call-<time>-<counter>`).
- `callFunction.catalogId` разрешается так: явный `catalogId` вызова, затем
  `catalogId` поверхности, затем стандартный basic-каталог v1.0. В исходящем
  сообщении `catalogId` всегда присутствует.
- `args` содержат разрешённые значения: `@path` и вложенные `@call`
  вычисляются по модели данных поверхности и контексту итератора.
- Ответ приходит как `agentFunctionResponse` с тем же `functionCallId` и
  ровно одним из `value` / `error`.

### 2.2 Публичный API

`a2ui-call-agent-function NAME &rest OPTIONS`:

- Позиционная форма: `NAME ARGS [SURFACE [CALLBACK [CATALOG]]]`.
- Keyword-форма: `:args`, `:surface` (объект или id), `:surface-id`,
  `:catalog` / `:catalog-id`, `:connection`, `:callback`,
  `:function-call-id`.
- Соединение по умолчанию — `a2ui--current-connection`, поверхность —
  `a2ui--current-surface`.
- Перед отправкой запись `functionCallId -> callback` кладётся в таблицу
  `:pending-agent-calls` соединения. Callback вызывается из
  `a2ui--handle-agent-function-response` и получает `agentFunctionResponse`.
  Без явного callback регистрируется `ignore`, чтобы ответ не считался
  неожиданным.
- Отправитель берётся из нового поля соединения `call-sender`; при его
  отсутствии используется `send` (совместимость с тестовыми и файловыми
  соединениями). Для файлового транспорта и при отсутствии отправителя
  пишется warning `AGENT_FUNCTION_UNAVAILABLE`, запись в pending не остаётся.
- Возвращается отправленный конверт или nil при ошибке/отсутствии канала.
- Ошибка отправки удаляет pending и пишет `TRANSPORT_ERROR`.

### 2.3 Fallback-маршрутизация

- В `a2ui--resolve-call` для неизвестной/нереализованной локально функции
  (кроме `@`-системных) и в `action.functionCall`:
  1. если в каталоге есть локальная реализация (`a2ui-register-function`) —
     она исполняется локально; `agentOnly` в свойствах/действиях отклоняется
     с `EXPRESSION_ERROR`, `requires-user-activation` без жеста — тоже;
  2. иначе, если у соединения есть канал вызова, отправляется
     `callAgentFunction`;
  3. иначе сохраняется прежняя ошибка `UNKNOWN_FUNCTION`.
- Для `action.functionCall` клик по `Button` считается пользовательским
  жестом (`requires-user-activation` разрешён). Ответ с `error` пишется в
  лог как `EXPRESSION_ERROR` с `functionCallId`.
- Для реактивных значений (`@call` в свойствах) кэш поверхности
  (`agent-calls`) хранит состояния `pending` / `done` / `error` по ключу
  (surface, catalogId, имя, аргументы). Повторная отрисовка не отправляет
  дубликат; после `agentFunctionResponse` значение сохраняется, поверхность
  помечается изменённой и перерисовывается. Ошибка сохраняется в кэше и
  пишется как `EXPRESSION_ERROR`, чтобы не было бесконечных повторов.
- `deleteSurface` удаляет поверхность вместе с кэшем; поздние ответы для
  удалённой поверхности игнорируются.

## 3. AG-UI

### 3.1 Исходящие сообщения

AG-UI не имеет бокового канала, поэтому рендер-агент сообщения уходят новым
run в том же `threadId` с пустым `messages` и `forwardedProps`:

- capabilities (`a2uiRendererCapabilities`, `a2uiClientCapabilities`);
- для `callAgentFunction`: `a2uiCallAgentFunction` = тело
  `callAgentFunction`;
- для `rendererFunctionResponse`: `a2uiRendererFunctionResponse` = тело
  `rendererFunctionResponse`;
- для совместимости с AG-UI/A2UI middleware, читающими список конвертов,
  `a2ui` = массив с полным конвертом (`{"version":"1.0", ...}`);
- действия сохраняют канонический вид
  `a2uiAction.userAction = {name, surfaceId, sourceComponentId, timestamp,
  context}`.

### 3.2 Входящие события

`callRendererFunction` и `agentFunctionResponse` приходят в
`ACTIVITY_SNAPSHOT` с `activityType = "a2ui-surface"` и
`content.a2ui_operations` (а также в legacy `CUSTOM` `a2ui`). Их разбор уже
есть в `a2ui-a2a-event-envelopes`; `a2ui--handle-call-renderer-function`
теперь всегда имеет `response-sender` для AG-UI и отвечает новым run с
`forwardedProps.a2uiRendererFunctionResponse`.

### 3.3 A2A и MCP

- A2A: `callAgentFunction` и `rendererFunctionResponse` идут через
  `message/send` с DataPart `application/a2ui+json`, `data` = массив из
  одного конверта (как ответ рендерера в P1).
- MCP: `callAgentFunction` вызывается инструментом `a2ui_call_function` с
  `arguments` = тело `callAgentFunction`; ответ рендерера — `tools/call`
  `a2ui_function_response` с телом `rendererFunctionResponse`. Результат
  `a2ui_call_function` проходит обычное извлечение конвертов, поэтому
  `agentFunctionResponse` попадает в таблицу ожидающих.

## 4. Тестирование и приёмка

- ERT: форма исходящего конверта, разрешение args/catalogId, pending и
  callback, ошибка/отсутствие канала, локальный вызов вместо отправки,
  `Button` с `action.functionCall`, fallback `@call` с кэшем и перерисовкой,
  AG-UI request-body для вызова и ответа, отсутствие
  `RENDERER_FUNCTION_UNAVAILABLE` для AG-UI, входящий
  `agentFunctionResponse` в `ACTIVITY_SNAPSHOT`, MCP `a2ui_call_function`.
- Гейты: `./test/run-tests.sh` (0 unexpected), число тестов совпадает с
  `grep -c '^(ert-deftest'`, `byte-compile` с
  `byte-compile-error-on-warn t` без предупреждений, удалить `.elc`.

## 5. Вне объёма

- Асинхронные `@checks`/валидация форм с отображением промежуточного
  loading-состояния (базовый fallback `@call` и API закрывают отправку
  запросов; отображение pending-состояния остаётся на виджетах).
- `formatString` `${...}`-шаблоны и полная реализация всех basic-функций
  рендерера.
- Изменение A2A/MCP wire-протоколов вне перечисленных сообщений.

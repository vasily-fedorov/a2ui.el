# Спецификация: соответствие A2UI v1.0 и исправление интеропа (P1-P8)

Дата: 2026-12-15.
Обновление 2026-12-16: ограничения этого документа на исходящий `callAgentFunction`
и AG-UI-канал функций сняты в
`docs/superpowers/specs/2026-12-16-a2ui-v10-functions-design.md`.
Источник требований: `task.md` (P1-P8).
Основание: живой прогон `a2ui.el` против `hermes-a2ui-adapter` и официального
`a2ui-e2e-agent`, сверка README и дизайн-спеки с кодом, сверка с локальным
`a2ui-upstream` (`specification/v1_0`, `catalogs/basic`).

## 1. Контекст и цель

Клиент уже покрывает транспорты A2A, AG-UI, MCP и версии v0.8/v0.9/v0.9.1/v1.0.
Остаются расхождения со стандартом и дефекты интеропа. Цель - закрыть все восемь
пунктов `task.md` так, чтобы:

- v1.0-сообщения работы с функциями обрабатываются по стандарту;
- неизвестный конверт не считается ошибкой соединения;
- протокольный лог на живом транспорте содержит кадры в обе стороны;
- capabilities объявляют все поддерживаемые версии;
- props компонентов валидируются по схемам каталога с предсказуемой ошибкой;
- `ACTIVITY_DELTA` применяется как JSON Patch к сохранённому activity;
- документация, спека и поведение совпадают;
- ход после терминальной A2A-задачи не отклоняется из-за `taskId`.

## 2. Принятые решения

1. **P1 - входящий RPC функций.** Реализуются приём `callRendererFunction` и ответ
   `rendererFunctionResponse`, приём `agentFunctionResponse` для таблицы ожидающих
   вызовов. Исходящий `callAgentFunction` не реализуется в рамках P1-P8 (рендерер
   его не отправляет); он добавлен отдельной задачей 2026-12-16, см.
   `2026-12-16-a2ui-v10-functions-design.md`. Подробности в разделе 3.
2. **Транспорты для ответа P1.** A2A - `message/send` с DataPart
   `application/a2ui+json`; MCP - `tools/call` инструмента
   `a2ui_function_response`; AG-UI в P1-P8 оставался без обратного канала, в
   файловом реплее канала нет и сейчас (fail closed). AG-UI-канал добавлен
   задачей 2026-12-16 через `forwardedProps`.
3. **P5 - источник схем.** Встраиваются компактные таблицы схем стандартного
   basic-каталога (v0.8, v0.9/v0.9.1, v1.0): обязательные props и типы. Плюс
   `:schema` из `a2ui-register-component` для расширений.
4. **P6 - JSON Patch.** Полный набор операций RFC 6902 (add, remove, replace,
   move, copy, test) по сохранённому содержимому activity.
5. **P2, P3, P4, P7, P8** - однозначные исправления по описанию ниже.

## 3. P1: RPC функций v1.0 (входящий)

### 3.1 Реестр функций

- Новый публичный API `a2ui-register-function NAME FN &key catalog allowed-callers
  requires-user-activation` (и `a2ui-unregister-function NAME &optional catalog`)
  по аналогии с `a2ui-register-component`.
- Каталог функций - хеш по ключу `(catalog . name)`, значение - plist
  `:handler`, `:allowed-callers`, `:requires-user-activation`.
- `catalog` - идентификатор каталога (URL стандартного basic-каталога или
  произвольная строка). По умолчанию - стандартный basic для v1.0.
- `allowed-callers` - одно из `"rendererOnly"`, `"agentOnly"`,
  `"rendererOrAgent"`, по умолчанию `"rendererOnly"`.
- `requires-user-activation` по умолчанию nil.
- `FN` вызывается как `(FN ARGS CONTEXT SURFACE)`; `ARGS` - объект аргументов
  (alist JSON), `CONTEXT` - nil для корня, `SURFACE` - поверхность или nil.
  Возвращает Lisp-значение, сериализуемое в JSON.
- Стандартные функции basic-каталога (required, regex, length, numeric, email,
  formatString, formatNumber, formatCurrency, formatDate, pluralize, openUrl,
  and, or, not) регистрируются метаданными с `allowedCallers = "rendererOnly"`;
  `openUrl` дополнительно `requiresUserActivation = true`. Локальные реализации
  для `callRendererFunction` им не нужны: агентский вызов всё равно должен
  отклоняться. Метаданные ищутся по стандартным URL basic-каталога для всех
  поддерживаемых версий (`a2ui-standard-catalog-ids`).

### 3.2 Обработка `callRendererFunction`

- `a2ui-handle-message` распознаёт `callRendererFunction` и
  `agentFunctionResponse` в v1.0 и передаёт их обработчикам; unknown-ветка сюда
  не попадает.
- Новая функция `a2ui--handle-call-renderer-function (connection payload version)`
  разбирает `surfaceId` (опционально), `functionCallId`, `callFunction.@call`,
  `callFunction.catalogId`, `callFunction.args`.
- Проверки по порядку:
  1. отсутствует `functionCallId`, или `callFunction.@call`, или
     `callFunction.catalogId` - ответ с ошибкой `INVALID_FUNCTION_CALL` (если
     `functionCallId` есть; иначе запись в лог и ответ невозможен);
  2. `catalogId` не является известным каталогом (стандартный basic любой
     поддерживаемой версии или каталог зарегистрированной функции) - ответ
     `INVALID_FUNCTION_CALL`;
  3. функция не зарегистрирована локально (или нет в метаданных стандартного
     каталога) - ответ `INVALID_FUNCTION_CALL`;
  4. `allowed-callers` не `agentOnly` и не `rendererOrAgent` - ответ
     `INVALID_FUNCTION_CALL` (текст с именем функции и значением
     `allowedCallers`);
  5. `requires-user-activation` - ответ `INVALID_FUNCTION_CALL` (агентский вызов
     без пользовательского жеста запрещён);
  6. `surfaceId` задан, но поверхности нет - ответ `INVALID_FUNCTION_CALL`.
- Аргументы резолвятся существующим механизмом значений (`a2ui--normalize-value`
  + `a2ui-resolve-value`): при заданном `surfaceId` - data model этой
  поверхности, корень `/`; без `surfaceId` - изолированная пустая модель. Ошибка
  резолва аргументов (`@path`, вложенный `@call`) или исключение в обработчике -
  ответ с ошибкой `EXECUTION_ERROR`.
- Успех - ответ с `functionCallId` и `value`.

### 3.3 Отправка `rendererFunctionResponse`

- В структуру соединения добавляется поле-отправитель ответа
  `response-sender` (функция одного аргумента - конверта ответа) или
  эквивалент; она не смешивается с `send` для пользовательских действий.
- A2A: `message/send`, message с `role` `"user"`, `messageId`, metadata
  capabilities (как у существующих запросов), `contextId` (если есть), БЕЗ
  `taskId`, и parts = вектор с DataPart `kind: "data"`,
  `metadata.mimeType` = канонический/legacy по `a2ui-write-deprecated-mime`,
  `data` = вектор из одного конверта `rendererFunctionResponse`. Передача
  использует существующий процесс/SSE-поток и логирование.
- MCP: `tools/call` с именем инструмента `a2ui_function_response` и
  `arguments` = `{functionCallId, value|error}`. Ошибка вызова пишется в лог
  transport-ошибкой.
- AG-UI и file: отправителя нет; функция НЕ выполняется, в лог соединения
  пишется warning (не `last-error`), потому что обратного канала в спецификации
  AG-UI/A2UI нет.
- Ответ `rendererFunctionResponse` содержит либо `value`, либо
  `error: {code, message}`.

### 3.4 `agentFunctionResponse`

- `a2ui-handle-message` принимает `agentFunctionResponse`; проверяет наличие
  `functionCallId` и хотя бы одного из `value`/`error`.
- В опциях соединения таблица ожидающих вызовов (`:pending-agent-calls`,
  хеш `functionCallId -> callback`); при совпадении callback вызывается и
  запись удаляется, при отсутствии - warning в лог (не ошибка).
- Исходящий `callAgentFunction` в P1-P8 не реализуется; ограничение снято
  задачей 2026-12-16 (`2026-12-16-a2ui-v10-functions-design.md`).

## 4. P2: неизвестный конверт - предупреждение

- Добавляется `a2ui--report-warning (connection code message)` (или
  эквивалент): пишет в `a2ui--connection-log` запись
  `(время 'warning код сообщение)`, не меняет `last-error`, не вызывает
  `a2ui-on-error-functions`.
- В `a2ui-handle-message` default-ветка вызывает `a2ui--report-warning` с кодом
  `UNKNOWN_MESSAGE` и текстом со списком ключей конверта, возвращает nil.
- Существующий тест `a2ui-unknown-envelope-is-reported` обновляется под новое
  поведение: ошибки в `last-error`/хуке нет, запись warning есть.

## 5. P3: протокольный лог на живом транспорте

- Формат записей как у файлового реплея: `(время 'received|'sent <строка>)`.
- A2A/AG-UI:
  - принятые SSE-события: их JSON payload логируется как `received`;
  - отправленные запросы (текст, действие, `rendererFunctionResponse`):
    логируются как `sent` (сериализованный JSON тела запроса);
  - `stderr` и ошибки остаются как есть.
- MCP: исходящие JSON-RPC запросы/уведомления - `sent`, входящие объекты
  (result/notification/request) - `received`; `stderr` и ошибки как есть.
- `a2ui-show-log` не меняет формат вывода. Дубликаты `:seen` не отключаются:
  лог отражает именно прошедшие по проводу кадры.

## 6. P4: capabilities и v0.9.1

- `a2ui-get-client-capabilities` по умолчанию перечисляет
  `("v0.8" "v0.9" "v0.9.1" "v1.0")`.
- Wire-ключ для v0.9.1 - `"v0.9.1"`, для v1.0 - `"1.0"` (уже в
  `a2ui-version-protocol-strings`).
- Тест `a2ui-client-capabilities-all-versions` ожидает ключи
  `("1.0" "v0.8" "v0.9" "v0.9.1")`.

## 7. P5: валидация props по схемам каталога

### 7.1 Схемы

- Встраиваемые компактные таблицы `a2ui--standard-component-schemas`:
  по версии (`v0.8`, `v0.9`/`v0.9.1`, `v1.0`) - ассоциация
  имя компонента -> `:required` (список обязательных свойств) и
  `:types` (свойство -> JSON-тип или список типов). Источник данных - официальные
  каталоги из `a2ui-upstream`:
  `specification/v0_8/json/standard_catalog_definition.json`,
  `catalogs/basic/v0_9` (совпадает с v0_9_1), `catalogs/basic/v1/catalog.json`.
- Для компонентов расширений используется `:schema` из
  `a2ui-register-component` (подмножество JSON Schema: `required`, `properties`
  с `type`; `allOf`/`$ref` не требуются). Нет схемы - валидация пропускается.

### 7.2 Правила

- Проверяются только компоненты, у которых есть схема: стандартный basic по
  версии поверхности и расширения с `:schema`.
- `required`: свойство должно присутствовать в normalized props.
- Типы: сравнивается литеральное значение (IR `:lit` или `:raw` JSON-значение).
  Динамическое значение (`:path`, `:call`) на этапе схемы не проверяется.
- Учитываются типы JSON: string, number, integer, boolean, array, object, null.
  Значения вида `{"path": ...}`/`{"@path": ...}` считаются динамическими.
- Нарушение: `a2ui--report-error` с кодом `VALIDATION_ERROR` (запись в лог и
  `last-error`), идентификатором компонента и перечнем нарушений. Ошибка
  привязывается к узлу при обработке
  `updateComponents`/`createSurface` (до рендера), чтобы не дублироваться на
  каждом патче. `a2ui--render-node` для узла с ошибками валидации не вызывает
  рендерер, а рисует chrome `⟪invalid: <id> (<type>): <reason>⟫`; остальная
  поверхность продолжает работать.

## 8. P6: ACTIVITY_DELTA

- В опциях соединения хранится содержимое activity по `messageId`
  (`:activities` меняет значение `t` на сам `content`).
- `ACTIVITY_SNAPSHOT` с `activityType = a2ui-surface` сохраняет `content` с
  учётом `replace` и текущей дедупликации; `a2ui_operations` извлекаются как
  раньше.
- `ACTIVITY_DELTA`: тот же `activityType`, ищет сохранённый `content` по
  `messageId`, применяет массив операций JSON Patch из `patch` (RFC 6902:
  add/remove/replace/move/copy/test; JSON Pointer с экранированием `~0`/`~1` и
  `-` для append в массивах), сохраняет обновлённый `content` и возвращает
  `a2ui_operations` из него. Неизвестный `messageId` или невалидный патч/не
  прошедший `test` - warning в лог, дельта не применяется, состояние не
  меняется.
- JSON Patch реализуется без внешних зависимостей, поверх существующего
  представления данных (alist/vector) и разбора JSON Pointer.

## 9. P7: документация

- `a2ui-connect-agui` docstring (PLATFORM): упомянуть `ACTIVITY_SNAPSHOT`
  (`content.a2ui_operations`), `CUSTOM` - только как legacy.
- `RUN_FINISHED` - явная ветка в `a2ui-a2a-event-envelopes` (nil) и фиксация в
  дизайн-спеке (RUN_STARTED/RUN_FINISHED/RUN_ERROR).
- Дизайн-спека `docs/superpowers/specs/2026-12-12-a2ui-el-design.md`: привести
  P1/P2/P5/P6/P7/P8 в соответствие с реализацией; отметить ограничения
  (в P1-P8: исходящий `callAgentFunction` не реализован, AG-UI/file без обратного
  канала для `rendererFunctionResponse`; AG-UI и исходящий вызов закрыты
  задачей 2026-12-16, file остаётся fail-closed).

## 10. P8: A2A taskId

- `a2ui--with-task-fields` перестаёт добавлять `taskId` в `message/send`;
  `contextId` добавляется как раньше.
- При получении статуса задачи в терминальном состоянии
  (`completed`/`failed`/`canceled`, в `result.status.state` или в
  status-update событии) `a2ui--connection-task-id` очищается; `contextId`
  сохраняется.
- ERT-тест: после терминального статуса исходящий `message/send` содержит
  `contextId` и не содержит `taskId`; тест на `a2ui--with-task-fields`.

## 11. Тестирование и приёмка

- TDD: на каждый пункт новые ERT-тесты; существующие тесты обновляются только
  там, где поведение меняется осознанно (`a2ui-unknown-envelope-is-reported`,
  `a2ui-client-capabilities-all-versions`).
- Гейты:
  - `./test/run-tests.sh` - все тесты, 0 unexpected;
  - `grep -c '^(ert-deftest' test/a2ui-test.el` совпадает с числом из `Ran`;
  - `byte-compile` с `byte-compile-error-on-warn t` - без предупреждений;
  - одиночная компиляция `a2ui-core.el` - без ошибок.
- Ручная проверка по `task.md`: живой e2e против официального
  `a2ui-e2e-agent` (текст + действие `sign_in`, `LAST-ERROR: nil`, две записи в
  `/e2e/log`) и против `hermes-a2ui-adapter`; проверить непустой
  `a2ui-show-log` и отсутствие `UNKNOWN_MESSAGE` на `callRendererFunction`.
  Если стенд недоступен, зафиксировать результат честно.

## 12. Вне объёма

- Исходящий `callAgentFunction` и асинхронный резолв агентских функций (вынесено
  в отдельную задачу 2026-12-16; AG-UI-канал там же, файловый реплей остаётся
  без канала).
- Полная валидация JSON Schema вне `required`/`type` (форматы, enum, oneOf,
  вложенные свойства).
- Изменение транспортов вне перечисленного (A2A/AG-UI/MCP протокол и SSE не
  переписываются).

# Обоснование ограничений FoodExpress

Студент: Лисанов Александр. Схема: `lisanov_food`.
Основание: [бизнес-правила](../docs/company-rules.md),
[FOOD-101–110](../docs/backlog.md), [ERD](../docs/erd.md).
Результаты проверок — в [tests.md](tests.md).

## Структура и типы

В итоговой схеме 13 таблиц и 8 ENUM. Ниже явно указаны изменения имён
относительно исходной ERD и причины этих изменений.

| Имя в задании | Физические таблицы | Исходное имя в итоговой схеме | Причина изменения |
|---|---|---|---|
| `order` | `order_data` | Представление `"order"` | Таблица хранит исходные данные заказа; комиссия, итог и статус оплаты вычисляются в представлении. |
| `payment` | `payment_data` | Представление `payment` | Таблица хранит данные попытки оплаты; сумма берётся из связанного заказа и отдельно не хранится. |
| `review` | `review_data` и `review_context` | Представление `review` | Автор и содержание отделены от заказа и объекта оценки для 3НФ. Обе части связаны по `review_id` и сохраняют FK к клиенту и заказу. |

Суффикс `_data` означает «данные» и выбран, чтобы отличать физические таблицы
от представлений с исходными именами. `_context` обозначает связь отзыва
с заказом и объектом оценки. Это осознанный выбор имён по BR-13.1–13.2,
а не требование 3НФ: нормальная форма зависит от структуры таблиц.
`"order"` по-прежнему пишется в кавычках, поскольку `order` — зарезервированное слово.

Имена остальных девяти таблиц, ID-полей и выходных колонок `get_statistic()`
сохранены. Дополнительная таблица отзыва разрешена FOOD-101 для нормализации;
концептуальная ERD не изменена. Представления `"order"`, `payment`, `review`
поддерживают запись через INSTEAD OF-триггеры, а `order_details`,
`payment_details`, `review_details` используются для чтения.

- ID — `uuid`, новые значения — через `exts.uuid_generate_v4()` (BR-11.1). В FK записываются существующие ID. Схема `exts` и расширение уже существуют и не пересоздаются (BR-13.3).
- Время — `timestamp`, `date`, `time`, часовой пояс сервера (BR-11.2).
- `varchar`: названия ресторанов, блюд, улиц и ФИО — до 200 символов; логин и категория — 100; телефон, дом и квартира/офис — 20; ID транзакции — 128. Описания и ссылки — `text` (BR-11.6).
- Цена — `numeric(12,2)`, суммы — `numeric(14,2)`, количество — `numeric(12,3)`, рейтинги и коэффициенты — `numeric(3,2)` (BR-11.6). Деньги округляются до копеек.

## ENUM

Значения реализованы без добавлений, по BR-11.5.

| Тип | Значения | Основание |
|---|---|---|
| `restaurant_status` | `активен`, `неактивен` | BR-4.3 |
| `product_status` | `доступно`, `нет_в_наличии`, `архив` | BR-5.5 |
| `courier_status` | `свободен`, `занят`, `на_доставке`, `уволен` | BR-6.2 |
| `order_status` | `создан`, `готовится`, `в_доставке`, `доставлен`, `отменён` | BR-7.7 |
| `order_pay_status` | `ожидает`, `оплачен`, `ошибка` | BR-7.9 |
| `payment_status` | `успех`, `ошибка`, `в_обработке` | BR-8.2 |
| `payment_type` | `карта`, `наличные`, `безнал` | BR-8.2 |
| `review_entity_type` | `блюдо`, `ресторан`, `заказ` | BR-9.1 |

## CHECK

Проверка непустоты — `btrim(value) <> ''`: запрещает также строку из обычных
пробелов. Перечисленные вместе ограничения созданы отдельно для каждого поля.

| Таблица | Ограничение | Условие и основание |
|---|---|---|
| `client` | `client_login_not_blank`, `client_phone_number_not_blank` | Непустые логин и телефон: BR-2.1, BR-11.3–11.4. |
| `client` | `client_password_md5_check` | Формат MD5: `^[0-9A-Fa-f]{32}$`, BR-2.3. |
| `address` | `address_street_not_blank`, `address_house_number_not_blank` | Непустые улица и дом: BR-3.1, BR-11.3–11.4. |
| `address` | `address_apartment_office_not_blank` | Квартира/офис — NULL либо непустая строка: BR-3.2. |
| `product_category` | `product_category_name_not_blank` | Непустое название: BR-5.7, BR-11.3–11.4. |
| `restaurant` | `restaurant_name_not_blank`, `restaurant_description_not_blank`, `restaurant_company_details_not_blank` | Непустые название, описание, реквизиты: BR-4.1, BR-4.5, BR-11.3–11.4. |
| `restaurant` | `restaurant_rating_check` | Рейтинг 0–5, NULL без отзывов: BR-4.2, BR-9.7. |
| `restaurant` | `restaurant_work_hours_check` | `work_end > work_start`: BR-4.4. Переход через полночь не поддерживается. |
| `product` | `product_name_not_blank`, `product_description_not_blank` | Непустые название и описание: BR-5.2, BR-11.3–11.4. |
| `product` | `product_photo_url_not_blank` | Фото — NULL либо непустая ссылка: BR-5.6. Доступность URL не проверяется. |
| `product` | `product_price_check` | Цена ≥ 0 и не NaN: BR-5.3. |
| `product` | `product_rating_check` | Рейтинг 0–5, NULL без отзывов: BR-5.4, BR-9.7. |
| `courier` | `courier_fio_not_blank`, `courier_phone_number_not_blank` | Непустые ФИО и телефон: BR-6.1, BR-11.3–11.4. |
| `courier` | `courier_dismissal_required_check` | При статусе `уволен` дата увольнения обязательна: BR-6.3. |
| `courier` | `courier_employment_dates_check` | Увольнение не раньше найма: BR-6.1, BR-6.3; проверка D.13 шаблона. |
| `courier` | `courier_coefficient_check` | Коэффициент 0.10–0.50: BR-6.4. |
| `courier_pay` | `courier_pay_year_check` | Год > 0: BR-10.1–10.2. |
| `courier_pay` | `courier_pay_month_check` | Месяц 1–12: BR-10.1–10.2. |
| `courier_pay` | `courier_pay_amount_check` | Выплата ≥ 0 и не NaN: BR-10.4. |
| `courier_pay` | `courier_pay_coefficient_check` | Применённый коэффициент 0.10–0.50: BR-6.4, BR-10.2. |
| `order_data` | `order_amount_check` | Стоимость блюд ≥ 0 и не NaN: BR-5.3, BR-7.10. |
| `order_data` | `order_total_amount_check` | `(order_amount + round(order_amount * 0.10, 2))::numeric(14,2) >= 1000`: минимум с комиссией, BR-7.11. |
| `order_data` | `order_delivery_required_check` | Доставленный заказ имеет время доставки: BR-7.12. |
| `order_data` | `order_delivery_time_check` | Доставка не раньше создания: BR-7.13. |
| `order_data` | `order_description_not_blank` | Непустое описание: BR-11.3–11.4. |
| `order_data` | `order_timestamp_finite_check` | `isfinite(order_timestamp)`: ±infinity исключены для календарного отчёта, BR-11.9, FOOD-108. Техническое ограничение. |
| `order_structure` | `order_structure_quantity_check` | Количество > 0 и не NaN; дробное разрешено: BR-7.15. |
| `order_structure` | `order_structure_unit_price_check` | Историческая цена ≥ 0 и не NaN: BR-5.3, BR-7.10. |
| `payment_data` | `payment_transaction_reference_not_blank` | Непустой ID транзакции: BR-8.2–8.3, BR-11.3–11.4. |
| `review_context` | `review_context_order_entity_check` | Для типа `заказ`: `entity_id = order_id`, BR-9.1–9.2. |
| `review_data` | `review_rating_check` | Оценка 1–5, допускается дробная: BR-9.4. |
| `review_data` | `review_description_not_blank` | Непустой текст: BR-9.3, BR-11.3–11.4. |
| `review_data` | `review_photo_url_not_blank` | Фото — NULL либо непустая ссылка: BR-9.3. |

Точность `numeric` ограничивает размер чисел. Приведение итога к `numeric(14,2)`
также запрещает переполнение. Для денег и количества NaN исключён явно;
для рейтингов и коэффициентов его исключают проверки диапазона.

## UNIQUE и PK

| Ограничение | Поля | Основание |
|---|---|---|
| `client_login_key` | `client(login)` | Уникальный логин, BR-2.2. |
| `client_phone_number_key` | `client(phone_number)` | Уникальный телефон клиента, BR-2.2. |
| `address_location_key` | `address(street, house_number, apartment_office)`, NULLS NOT DISTINCT | Один записанный адрес — один UUID, BR-3.1, BR-3.3. NULL квартиры также учитывается; разные написания адреса не распознаются. |
| `restaurant_address_key` | `restaurant(address_id)` | Два ресторана не делят адрес, BR-3.3–3.4. |
| `payment_transaction_reference_key` | `payment_data(transaction_reference)` | Уникальный внешний ID транзакции, BR-8.3. |
| `payment_one_success_per_order` | `payment_data(order_id) WHERE status = 'успех'` | Не более одного успеха, BR-8.1. Наличие успеха проверяет триггер. |
| `review_context_order_entity_key` | `review_context(order_id, entity_type, entity_id)` | Один отзыв на объект в заказе, BR-9.5. |
| `client_address_pkey` | `(client_id, address_id)` | Нет повторной привязки, BR-2.5. |
| `order_structure_pkey` | `(order_id, product_id)` | Одно блюдо — одна позиция, BR-7.16. |
| `courier_pay_pkey` | `(year, month, courier_id)` | Одна выплата курьеру за месяц, BR-10.3. |

У остальных сущностей PK — соответствующий UUID (BR-11.1).
Обе части отзыва используют один `review_id`. Год и месяц — части периода,
`transaction_reference` — внешний ID провайдера, не FK.
Уникальность названий ресторанов, блюд, категорий и телефона курьера не задана
бизнес-правилами и не добавлена.

## FK и связи ERD

Все 15 связей концептуальной ERD представлены физическими FK: каждая ссылка
требует существующей родительской строки. Сущность REVIEW реализована двумя таблицами с общим ключом.

| Связь ERD | Ограничение | Физическая связь | Основание |
|---|---|---|---|
| CLIENT → CLIENT_ADDRESS | `client_address_client_fk` | `client_address(client_id) → client(client_id)` | BR-2.4, BR-3.5. |
| ADDRESS → CLIENT_ADDRESS | `client_address_address_fk` | `client_address(address_id) → address(address_id)` | BR-2.4, BR-3.4. |
| ADDRESS → RESTAURANT | `restaurant_address_fk` | `restaurant(address_id) → address(address_id)` | BR-3.3. |
| RESTAURANT → PRODUCT | `product_restaurant_fk` | `product(restaurant_id) → restaurant(restaurant_id)` | BR-5.1. |
| PRODUCT_CATEGORY → PRODUCT | `product_category_fk` | `product(product_category_id) → product_category(product_category_id)` | BR-5.1, BR-5.7. |
| COURIER → COURIER_PAY | `courier_pay_courier_fk` | `courier_pay(courier_id) → courier(courier_id)` | BR-10.1, BR-10.6. |
| CLIENT → ORDER | `order_client_fk` | `order_data(client_id) → client(client_id)` | BR-7.1–7.2. |
| ADDRESS → ORDER | `order_address_fk` | `order_data(address_id) → address(address_id)` | BR-7.4. |
| RESTAURANT → ORDER | `order_restaurant_fk` | `order_data(restaurant_id) → restaurant(restaurant_id)` | BR-7.2. |
| COURIER → ORDER | `order_courier_fk` | `order_data(courier_id) → courier(courier_id)` | BR-1.3, BR-7.5. |
| ORDER → PAYMENT | `payment_order_fk` | `payment_data(order_id) → order_data(order_id)` | BR-8.1. |
| ORDER → ORDER_STRUCTURE | `order_structure_order_fk` | `order_structure(order_id) → order_data(order_id)` | BR-7.14. |
| PRODUCT → ORDER_STRUCTURE | `order_structure_product_fk` | `order_structure(product_id) → product(product_id)` | BR-7.14–7.15. |
| CLIENT → REVIEW | `review_client_fk` | `review_data(client_id) → client(client_id)` | BR-9.2. |
| ORDER → REVIEW | `review_context_order_fk` | `review_context(order_id) → order_data(order_id)` | BR-9.2. |

Дополнительные FK:

| Ограничение | Физическая связь | Основание |
|---|---|---|
| `order_client_address_fk` | `order_data(client_id, address_id) → client_address(client_id, address_id)` | Адрес принадлежит клиенту заказа, BR-7.4. |
| `review_context_review_fk` | `review_context(review_id) → review_data(review_id)` | Контекст имеет автора и содержание, BR-9.2–9.3, BR-11.3; декомпозиция FOOD-101. |
| `review_data_context_fk` | `review_data(review_id) → review_context(review_id)` | Содержание имеет заказ и объект оценки, BR-9.1–9.2, BR-11.3; декомпозиция FOOD-101. |

FK между частями отзыва — `DEFERRABLE INITIALLY DEFERRED`, ON UPDATE/DELETE
NO ACTION. Обе части создаются, меняются и удаляются одной транзакцией;
к COMMIT непарных строк быть не может. Остальные FK имеют ON DELETE RESTRICT,
кроме `client_address_client_fk`: CASCADE удаляет привязки клиента, сохраняя адреса.
ON UPDATE — NO ACTION. Так сохраняется история заказов, оплат, отзывов и выплат.

## NOT NULL

Все хранимые поля обязательны по BR-11.3, кроме перечисленных ниже.
Дополнительные основания: клиент — BR-2.1; ресторан — BR-4.1, BR-4.4–4.5;
блюдо — BR-5.1–5.2; курьер — BR-6.1; заказ — BR-7.1–7.10; оплата — BR-8.2;
отзыв — BR-9.1–9.4; адрес — BR-3.1; категория — BR-5.7; выплата — BR-10.1–10.3;
связи — BR-2.5, BR-7.14. Все поля `review_context` и оба поля составного FK адреса
обязательны, поэтому NULL не позволяет обойти связь.

| Таблица | Поле с разрешённым NULL | Основание |
|---|---|---|
| `address` | `apartment_office` | Дом/вход без квартиры, BR-3.2. |
| `product` | `photo_url` | Необязательное фото, BR-5.6. |
| `review_data` | `photo_url` | Необязательное фото, BR-9.3. |
| `product`, `restaurant` | `rating` | Нет отзывов, BR-9.7. |
| `courier` | `dismissal_date` | Работающий курьер, BR-6.3. |
| `order_data` | `delivery_timestamp` | Заказ ещё не доставлен, BR-7.12. |

У вычисляемых полей представлений нет отдельного NOT NULL. Непустой результат
обеспечивают обязательные исходные данные, FK и формулы.

## DEFAULT и представления

| Поле | Значение | Основание |
|---|---|---|
| UUID-PK самостоятельных сущностей | `exts.uuid_generate_v4()` | BR-11.1; явный UUID разрешён при импорте. |
| `order_timestamp`, `transaction_timestamp`, `review_timestamp` | `localtimestamp` | BR-7.1, BR-8.2, BR-9.3, BR-11.2; исторические даты разрешены. |
| `courier.coefficient` | `0.10` | BR-6.5. |
| `"order".commission` | `round(order_amount * 0.10, 2)` | BR-1.4, BR-7.10. |
| `"order".total_amount`, `payment.amount` | `order_amount + round(order_amount * 0.10, 2)` | BR-1.5, BR-7.10, BR-8.4. |
| `"order".pay_status` | Есть успех — `оплачен`; все попытки ошибочны — `ошибка`; иначе — `ожидает` | BR-8.7. Без попыток принято `ожидает`. |

Комиссия, итог и сумма попытки вычисляются из текущей стоимости заказа.
Автор `review.client_id` читается из сохранённого `review_data.client_id`.

В представлениях UUID и время имеют DEFAULT; явный NULL этих обязательных полей
отклоняется. Для вычисляемых полей пропуск и NULL означают «вычислить»;
переданное ненулевое значение должно совпасть с расчётом. При UPDATE разрешено
неизменённое производное значение OLD, даже если его источник изменён;
RETURNING возвращает новый расчёт.

При INSERT в `review` пропуск/NULL автора заполняется клиентом заказа.
При переносе отзыва в другой заказ неизменённый входной автор OLD заменяется
клиентом нового заказа. Явно изменённый UUID должен соответствовать заказу.
Результат хранится в `review_data`; прямой NULL в её `client_id` запрещён.

Представления поддерживают SELECT/INSERT/UPDATE/DELETE/RETURNING, но не TRUNCATE,
ON CONFLICT и использование как цели FK. Очистка — через `erase_test_data()`.
При конкурентном изменении строки устаревшая запись отклоняется с `40001`:
транзакцию нужно повторить после чтения. В примере E.3 клиент и объект должны
принадлежать выбранному заказу; независимые LIMIT 1 этого не гарантируют.

## Межтабличные проверки

- **Оплата:** `payment_one_success_per_order` запрещает второй успех; `check_payment_consistency()` требует ровно один успех к COMMIT (BR-8.1). Заказ, состав и оплата записываются одной транзакцией. `ожидает`/`ошибка` возможны внутри неё, после COMMIT каждый заказ оплачен. Это выбранная трактовка BR-8.1/8.7; длительная асинхронная оплата между транзакциями не поддерживается. Неверный явно переданный статус оплаты отклоняется. Тип оплаты относится к попытке (BR-8.6), данные карт не хранятся (BR-1.7, BR-8.5).
- **Состав:** `check_order_consistency()` требует хотя бы одну позицию, блюда только из ресторана заказа и `order_amount = round(sum(unit_price * quantity), 2)` (BR-7.3, BR-7.10, BR-7.14). Смена ресторана блюда также проверяется. Округление — после суммирования. `unit_price` сохраняет цену заказа и не меняется вместе с меню; передаётся при создании позиции.
- **Отзыв:** автор совпадает с клиентом заказа; ресторан — с рестораном заказа; блюдо входит в состав; отзыв на заказ указывает на этот заказ (BR-9.2). Проверяются изменения обеих частей, заказа и состава. Если меняется клиент заказа, авторы отзывов обновляются в той же транзакции; автоматически они не меняются. Проверки действуют и при прямой записи в таблицы. Запрета отзывов на недоставленный заказ нет.
- **Рейтинг:** `rating_change()` при INSERT/UPDATE/DELETE обеих частей пересчитывает старую и новую цели, округляя среднее до двух знаков. Без отзывов — NULL, у заказа агрегата нет (BR-9.6–9.7). Функция не меняет отзывы и не вызывает себя. Прямое ручное изменение `product.rating`/`restaurant.rating` отдельно не запрещено.

Проверки заказа вызывают `order_consistency_check`,
`order_structure_consistency_check`, `product_restaurant_consistency_check`;
оплаты — `order_payment_consistency_check`, `payment_90_consistency_check`.
`order_structure_truncate_check` и `payment_truncate_check` проверяют очистку.
Проверки согласованности отложены до COMMIT; их можно вызвать раньше через
`SET CONSTRAINTS ALL IMMEDIATE` после заполнения связанных данных.
Блокировки согласуют параллельные изменения. Триггеры TRUNCATE сразу запрещают
отдельно очистить оплаты или позиции с сохранением заказов; очистка отзывов
сбрасывает рейтинги. `erase_test_data()` очищает все 13 таблиц одним TRUNCATE;
повторный вызов допустим и не удаляет объекты схемы (FOOD-103).

## 3НФ

Для нетривиальной зависимости `X → A` в 3НФ `X` должен быть сверхключом
либо `A` — частью потенциального ключа. Здесь проверяются зависимости
из бизнес-правил, а не случайные совпадения тестовых данных.

| Таблица | Ключи и зависимости |
|---|---|
| `client` | `client_id`, уникальные `login`, `phone_number` определяют строку. |
| `address` | `address_id`; уникальное сочетание адресных полей с NULLS NOT DISTINCT. |
| `client_address` | Ключ `(client_id, address_id)`; неключевых полей нет. |
| `product_category` | `product_category_id → product_category_name`. |
| `restaurant` | `restaurant_id` и уникальный `address_id` определяют строку. |
| `product` | `product_id` определяет все атрибуты блюда; название, ресторан и категория по отдельности — нет. |
| `courier` | `courier_id` определяет сведения и коэффициент; статус не определяет конкретную дату увольнения. |
| `courier_pay` | `(year, month, courier_id) → amount, coefficient_used`; коэффициент не определяет сумму. |
| `order_data` | `order_id` определяет данные заказа; вычисляемые комиссия, итог и статус оплаты не хранятся. |
| `order_structure` | `(order_id, product_id) → quantity, unit_price`; историческая цена не зависит только от `product_id`. |
| `payment_data` | `payment_id` и уникальный `transaction_reference` определяют строку; суммы нет. Частичный индекс успеха не делает `order_id` ключом всей таблицы. |
| `review_data` | `review_id → client_id, review_timestamp, description, photo_url, rating`; `order_id` отсутствует. |
| `review_context` | Ключи `review_id` и `(order_id, entity_type, entity_id)`; `client_id` отсутствует. |

При заданных зависимостях таблицы соответствуют 3НФ. Комиссия и итог вычисляются,
поэтому зависимость `order_amount → commission, total_amount` не хранится.
Сумма оплаты также вычисляется, устраняя `payment.order_id → amount`.
Статус оплаты не хранится, включая постоянное `оплачен` в зафиксированных данных.

`review_data` и `review_context` пересекаются только по `review_id` — ключу
обеих таблиц. JOIN восстанавливает отзыв без размножения строк, взаимные FK
исключают непарные части. Поэтому декомпозиция не теряет данные.
`order_id → client_id` проверяется между таблицами и не нарушает 3НФ каждой из них.
Полиморфные ограничения типа объекта не задают эту зависимость для всей таблицы.

`order_amount` хранится как проверяемый итог состава, рейтинги — как агрегаты
отзывов по FOOD-105. Межтабличный агрегат сам по себе не создаёт зависимости
между неключевыми полями одной таблицы.

## Процедуры и отчёты

| Объект | Решение |
|---|---|
| `add_product` | `p_rating` принимает только NULL: новое блюдо ещё без отзывов, BR-9.7. Поэтому пример E.1 с 4.5 отклоняется. Проверяются родительские ID, непустые поля и цена до округления, включая `-0.001` (FOOD-104). |
| `insert_test_data(n)` | Добавляет партию без очистки: `n` клиентов/курьеров/категорий/ресторанов; `5n` адресов/блюд/заказов/оплат/отзывов; `4n` привязок; нужные позиции (BR-11.7). Каждый отзыв имеет по строке в обеих частях. `6n` выплат — за текущий и пять предыдущих месяцев (BR-10.7). Первый курьер активен (BR-6.6). |
| `courier_salary()` | Доставленные заказы текущего месяца по `order_timestamp` (C.8). Сначала выплата по сохранённому коэффициенту месяца, затем новый коэффициент. Повторный расчёт обновляет сумму, сохраняя `coefficient_used`. Уволенный получает выплату без смены коэффициента (BR-10.2–10.6). Расписание запуска не создаётся. |
| `get_statistic()` | Пять имён полей по BR-13.2. Один MATERIALIZED CTE доставленных заказов; деньги считаются до JOIN позиций. Лучшее блюдо — по количеству, клиент — по числу заказов; ничья — `random()`. `best_user = client.login` (BR-2.6). Без доставок сумма 0, среднее и победители NULL. |
| `how_much_money` | Рекурсивный CTE и LAG после заполнения месяцев без заказов (BR-11.9). Выплаты агрегируются отдельно. Без доставленных заказов отчёт пуст. Выплата в месяце без заказов даёт отрицательную прибыль по формуле FOOD-108, несмотря на нулевой пример. |

Даты генератора — пересечение последних 180 дней и шести календарных месяцев;
ENUM — `enum_range()`, пароль — `md5(random()::text)`, UUID — `exts.uuid_generate_v4()`.
Прямых вызовов собственных функций/процедур в генераторе нет; триггеры работают
автоматически. Индексы `payment_order_idx`, `review_context_entity_idx` помогают
поиску, но не заменяют правильную агрегацию (BR-11.8).

## Права и архив

`grants.sql` выполняется после создания схемы или восстановления архива.
Он настраивает LOGIN-роль `inspector` с паролем FOOD-109, правами схемы и её
таблиц, представлений, последовательностей, процедур, функций и ENUM.
Для UUID выдаются USAGE схемы `exts` и EXECUTE функции; `search_path` —
`lisanov_food, exts`. Доступны необходимые представления метаданных.
Суперпользовательские права, создание ролей и членство во владельце схемы
не выдаются; старые административные атрибуты существующей роли не сбрасываются.

Архив FOOD-110 содержит только `lisanov_food` и данные, формат — `pg_dump -Fc`,
без ACL. `exts`/`uuid-ossp` подготавливаются отдельно (BR-13.3), права — через
`grants.sql`. Протокол восстановления, сравнения данных и входа под `inspector`
приведён в [tests.md](tests.md).

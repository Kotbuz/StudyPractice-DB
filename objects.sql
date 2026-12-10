-- Представления (Views)

-- Текущая занятость столов: стол, зона, статус и активный заказ
CREATE OR REPLACE VIEW v_table_status AS
SELECT
    t.id                AS table_id,
    t.table_number,
    t.capacity,
    z.name              AS zone_name,
    t.current_status,
    o.id                AS active_order_id,
    e.first_name || ' ' || e.last_name AS waiter_name,
    o.created_at        AS order_opened_at
FROM tables AS t
JOIN zones AS z          ON z.id = t.zone_id
LEFT JOIN orders AS o    ON o.table_id = t.id
                        AND o.order_status IN ('Новый', 'Готовится', 'Подан')
LEFT JOIN employees AS e ON e.id = o.employee_id
ORDER BY t.table_number;


-- Финансовая сводка по дням на основе оплаченных заказов
CREATE OR REPLACE VIEW v_daily_revenue AS
SELECT
    o.closed_at::date        AS report_date,
    count(DISTINCT o.id)     AS orders_count,
    sum(o.total_amount)      AS revenue,
    round(avg(o.total_amount), 2) AS avg_check
FROM orders AS o
WHERE o.order_status = 'Оплачен'
GROUP BY o.closed_at::date
ORDER BY report_date;


-- Загрузка официантов: число заказов, выручка и средний чек
CREATE OR REPLACE VIEW v_waiter_performance AS
SELECT
    e.id,
    e.first_name || ' ' || e.last_name AS waiter_name,
    count(o.id)                        AS orders_count,
    coalesce(sum(o.total_amount), 0)   AS total_revenue,
    coalesce(round(avg(o.total_amount), 2), 0) AS avg_check
FROM employees AS e
LEFT JOIN orders AS o ON o.employee_id = e.id AND o.order_status = 'Оплачен'
WHERE e.role = 'Официант' AND e.is_active = TRUE
GROUP BY e.id, e.first_name, e.last_name
ORDER BY total_revenue DESC;


-- Журнал аудита (нужен триггеру логирования)

CREATE TABLE IF NOT EXISTS audit_log (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name   VARCHAR(64)  NOT NULL,
    operation    VARCHAR(10)  NOT NULL,
    record_id    INT,
    changed_by   VARCHAR(100) NOT NULL DEFAULT current_user,
    changed_at   TIMESTAMP    NOT NULL DEFAULT current_timestamp,
    details      TEXT
);







-- Хранимые процедуры (бизнес-логика)

-- Создание брони с автопоиском/созданием гостя и проверкой занятости стола
CREATE OR REPLACE PROCEDURE create_reservation(
    p_guest_phone   VARCHAR,
    p_guest_name    VARCHAR,
    p_table_id      INT,
    p_res_date      DATE,
    p_start_time    TIME,
    p_end_time      TIME,
    p_guest_count   INT,
    p_employee_id   INT,
    p_notes         VARCHAR DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_guest_id      INT;
    v_capacity      INT;
    v_conflicts     INT;
BEGIN
    -- ищем гостя по телефону, при отсутствии — создаем карточку
    SELECT id INTO v_guest_id FROM guests WHERE phone = p_guest_phone;
    IF v_guest_id IS NULL THEN
        INSERT INTO guests (name, phone)
        VALUES (p_guest_name, p_guest_phone)
        RETURNING id INTO v_guest_id;
    END IF;

    -- проверяем существование стола и его вместимость
    SELECT capacity INTO v_capacity FROM tables WHERE id = p_table_id;
    IF v_capacity IS NULL THEN
        RAISE EXCEPTION 'Стол с id=% не найден', p_table_id;
    END IF;
    IF v_capacity < p_guest_count THEN
        RAISE EXCEPTION 'Вместимость стола (%) меньше числа гостей (%)',
            v_capacity, p_guest_count;
    END IF;

    -- проверяем пересечение с активными бронями
    SELECT count(*) INTO v_conflicts
    FROM reservations
    WHERE table_id = p_table_id
      AND reservation_date = p_res_date
      AND reservation_status IN ('Ожидается', 'Гости пришли')
      AND (start_time, end_time_estimated) OVERLAPS (p_start_time, p_end_time);

    IF v_conflicts > 0 THEN
        RAISE EXCEPTION 'Стол % уже забронирован на указанное время', p_table_id;
    END IF;

    INSERT INTO reservations
        (guest_id, table_id, employee_id, reservation_date, start_time,
         end_time_estimated, guest_count, reservation_status, special_notes)
    VALUES
        (v_guest_id, p_table_id, p_employee_id, p_res_date, p_start_time,
         p_end_time, p_guest_count, 'Ожидается', p_notes);

    -- помечаем стол как забронированный
    UPDATE tables SET current_status = 'Забронирован' WHERE id = p_table_id;
END;
$$;


-- Открытие заказа при приходе гостей по брони
CREATE OR REPLACE PROCEDURE open_order_from_reservation(
    p_reservation_id INT,
    p_waiter_id      INT
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_table_id  INT;
BEGIN
    SELECT table_id INTO v_table_id
    FROM reservations
    WHERE id = p_reservation_id;

    IF v_table_id IS NULL THEN
        RAISE EXCEPTION 'Бронь с id=% не найдена', p_reservation_id;
    END IF;

    UPDATE reservations
    SET reservation_status = 'Гости пришли'
    WHERE id = p_reservation_id;

    INSERT INTO orders (table_id, employee_id, order_status)
    VALUES (v_table_id, p_waiter_id, 'Новый');

    UPDATE tables SET current_status = 'Занят' WHERE id = v_table_id;
END;
$$;


-- Закрытие заказа (оплата) и освобождение стола
CREATE OR REPLACE PROCEDURE close_order_and_release_table(
    p_order_id INT
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_table_id INT;
BEGIN
    SELECT table_id INTO v_table_id FROM orders WHERE id = p_order_id;

    IF v_table_id IS NULL THEN
        RAISE EXCEPTION 'Заказ с id=% не найден', p_order_id;
    END IF;

    UPDATE orders
    SET order_status = 'Оплачен',
        closed_at    = current_timestamp
    WHERE id = p_order_id;

    UPDATE tables SET current_status = 'Свободен' WHERE id = v_table_id;
END;
$$;







-- Триггеры (автоматизация и защита целостности)

-- Стоп-лист: запрет продажи недоступного блюда
CREATE OR REPLACE FUNCTION trg_check_stop_list()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_available BOOLEAN;
BEGIN
    SELECT is_available INTO v_available
    FROM menu_items
    WHERE id = NEW.menu_item_id;

    IF v_available IS FALSE THEN
        RAISE EXCEPTION 'Блюдо id=% находится в стоп-листе и не может быть продано',
            NEW.menu_item_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER check_stop_list_before_insert
BEFORE INSERT ON order_details
FOR EACH ROW
EXECUTE FUNCTION trg_check_stop_list();


-- Автоматический пересчет итоговой суммы заказа
CREATE OR REPLACE FUNCTION trg_recalculate_order_total()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_order_id INT;
BEGIN
    v_order_id := COALESCE(NEW.order_id, OLD.order_id);

    UPDATE orders
    SET total_amount = COALESCE((
        SELECT sum(quantity * price_fact)
        FROM order_details
        WHERE order_id = v_order_id
    ), 0.00)
    WHERE id = v_order_id;

    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER recalculate_order_total
AFTER INSERT OR UPDATE OR DELETE ON order_details
FOR EACH ROW
EXECUTE FUNCTION trg_recalculate_order_total();


-- Логирование изменений статуса заказа в audit_log
CREATE OR REPLACE FUNCTION trg_log_order_status()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.order_status <> OLD.order_status THEN
        INSERT INTO audit_log (table_name, operation, record_id, details)
        VALUES (
            'orders',
            'UPDATE',
            NEW.id,
            format('Статус заказа изменен: "%s" -> "%s"',
                   OLD.order_status, NEW.order_status)
        );
    END IF;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER log_order_status
AFTER UPDATE ON orders
FOR EACH ROW
EXECUTE FUNCTION trg_log_order_status();




-- Демонстрация работы объектов

-- Проверка представлений
SELECT * FROM v_table_status;
SELECT * FROM v_daily_revenue;
SELECT * FROM v_waiter_performance;

-- Проверка процедуры создания брони
CALL create_reservation('+79990000001', 'Тестовый Гость', 2, DATE '2026-12-01',
                        TIME '19:00', TIME '21:00', 3, 2, 'У окна');

-- Проверка процедуры открытия заказа по брони
CALL open_order_from_reservation(1, 3);

-- Проверка процедуры закрытия заказа
CALL close_order_and_release_table(2);

-- Проверка триггера пересчета суммы: добавим позицию и посмотрим итог
INSERT INTO order_details (order_id, menu_item_id, quantity, price_fact)
VALUES (10, 13, 1, 480.00);
SELECT id, total_amount FROM orders WHERE id = 10;

-- Проверка логирования статуса заказа
SELECT * FROM audit_log ORDER BY changed_at DESC;

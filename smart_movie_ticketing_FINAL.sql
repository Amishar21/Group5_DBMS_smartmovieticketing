-- ============================================================
--  SMART MOVIE TICKETING AND REVENUE OPTIMIZATION SYSTEM
--  Course: UCS310 – Database Management Systems
--  Institute: Thapar Institute of Technology
--  Group: Uday Garg | Ujjwal Pant | Amishar Pal
-- ============================================================
--  FINAL VERSION: Complete feature set for viva:
--    • Seat HOLD system (10-minute expiry via hold_expiry column)
--    • Race-condition prevention (SELECT ... FOR UPDATE)
--    • ACID-compliant booking confirmation logic
--    • Dynamic pricing via FUNCTION + PROCEDURE (occupancy + peak-hour)
--    • Seat-type price multipliers (regular / premium / recliner)
--    • Price change logging (Pricing_Log)
--    • Real-time seat availability VIEW (Available_Seats)
--    • TRIGGER: prevent_double_booking (safety layer before INSERT)
--    • FUNCTION: Calculate_Price (synopsis-matching dynamic pricing)
--    • Window function RANKING for peak-demand shows
--    • Exception handling (EXIT HANDLER + ROLLBACK) in all procedures
-- ============================================================

-- ============================================================
-- SECTION 0: DATABASE SETUP
-- ============================================================

-- ── Timeout & session settings ───────────────────────────────
-- Prevents MySQL Workbench "Error 2013: Lost connection" which
-- occurs when recursive CTEs generating seat data exceed the
-- default 30-second read timeout.
-- NOTE: If you still see Error 2013, also go to:
--   Edit → Preferences → SQL Editor → DBMS connection read
--   timeout interval → set to 600, then reconnect.
SET SESSION net_read_timeout       = 600;   -- client read  timeout (default 30s)
SET SESSION net_write_timeout      = 600;   -- client write timeout (default 60s)
SET SESSION wait_timeout           = 28800; -- idle connection timeout
SET SESSION interactive_timeout    = 28800; -- interactive session timeout
SET SESSION cte_max_recursion_depth = 1000; -- recursion cap for seat-gen CTEs

DROP DATABASE IF EXISTS movie_ticketing;
CREATE DATABASE movie_ticketing;
USE movie_ticketing;

-- ============================================================
-- SECTION 1: DDL – TABLE CREATION (Normalized to 3NF)
-- ============================================================

-- 1.1 Users (Admin + Customers)
CREATE TABLE Users (
    user_id      INT           AUTO_INCREMENT PRIMARY KEY,
    name         VARCHAR(100)  NOT NULL,
    email        VARCHAR(150)  UNIQUE NOT NULL,
    phone        VARCHAR(15),
    role         ENUM('admin','customer') NOT NULL DEFAULT 'customer',
    created_at   TIMESTAMP     DEFAULT CURRENT_TIMESTAMP
);

-- 1.2 Movies
CREATE TABLE Movies (
    movie_id     INT           AUTO_INCREMENT PRIMARY KEY,
    title        VARCHAR(200)  NOT NULL,
    genre        VARCHAR(50),
    duration     INT           NOT NULL COMMENT 'Duration in minutes',
    language     VARCHAR(30)   NOT NULL DEFAULT 'English',
    release_date DATE          NOT NULL
);

-- 1.3 Theatres
CREATE TABLE Theatres (
    theatre_id   INT           AUTO_INCREMENT PRIMARY KEY,
    name         VARCHAR(150)  NOT NULL,
    city         VARCHAR(100)  NOT NULL
);

-- 1.4 Screens
CREATE TABLE Screens (
    screen_id    INT           AUTO_INCREMENT PRIMARY KEY,
    theatre_id   INT           NOT NULL,
    screen_name  VARCHAR(50)   NOT NULL,
    total_seats  INT           NOT NULL,
    FOREIGN KEY (theatre_id) REFERENCES Theatres(theatre_id)
        ON DELETE CASCADE ON UPDATE CASCADE
);

-- 1.5 Seats (per screen)
CREATE TABLE Seats (
    seat_id      INT           AUTO_INCREMENT PRIMARY KEY,
    screen_id    INT           NOT NULL,
    seat_number  VARCHAR(10)   NOT NULL,
    seat_type    ENUM('regular','premium','recliner') NOT NULL DEFAULT 'regular',
    UNIQUE KEY uq_seat (screen_id, seat_number),
    FOREIGN KEY (screen_id) REFERENCES Screens(screen_id)
        ON DELETE CASCADE ON UPDATE CASCADE
);

-- 1.6 Shows
CREATE TABLE Shows (
    show_id      INT           AUTO_INCREMENT PRIMARY KEY,
    movie_id     INT           NOT NULL,
    screen_id    INT           NOT NULL,
    show_time    DATETIME      NOT NULL,
    base_price   DECIMAL(8,2)  NOT NULL CHECK (base_price > 0),
    FOREIGN KEY (movie_id)  REFERENCES Movies(movie_id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    FOREIGN KEY (screen_id) REFERENCES Screens(screen_id)
        ON DELETE CASCADE ON UPDATE CASCADE
);

-- 1.7 Bookings
--     status extended to include 'held' for the temporary hold state
CREATE TABLE Bookings (
    booking_id   INT           AUTO_INCREMENT PRIMARY KEY,
    user_id      INT           NOT NULL,
    show_id      INT           NOT NULL,
    booking_time TIMESTAMP     DEFAULT CURRENT_TIMESTAMP,
    total_amount DECIMAL(10,2) NOT NULL,
    status       ENUM('held','confirmed','cancelled') NOT NULL DEFAULT 'confirmed',
    FOREIGN KEY (user_id) REFERENCES Users(user_id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    FOREIGN KEY (show_id) REFERENCES Shows(show_id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

-- 1.8 Booking_Seats (resolve M:M between Bookings and Seats)
--     UNIQUE on (show_id, seat_id) prevents double booking
--
--     NEW COLUMNS added for the HOLD system:
--       status      – 'held' while pending; 'confirmed' after payment
--       hold_expiry – timestamp after which a 'held' seat auto-expires
--                     (set to NOW() + 10 minutes at insert time)
--
--     The UNIQUE constraint (show_id, seat_id) still applies globally,
--     so only ONE record per seat-per-show can ever exist at a time.
--     Expired holds are deleted by sp_expire_held_seats before new
--     holds are placed, ensuring the slot is freed before reuse.
CREATE TABLE Booking_Seats (
    booking_id   INT           NOT NULL,
    seat_id      INT           NOT NULL,
    show_id      INT           NOT NULL,          -- denormalized for fast UNIQUE check
    -- ── HOLD SYSTEM ─────────────────────────────────────────────────
    status       ENUM('held','confirmed')
                               NOT NULL DEFAULT 'held',
    hold_expiry  DATETIME      NOT NULL
                               DEFAULT (DATE_ADD(NOW(), INTERVAL 10 MINUTE)),
    -- ────────────────────────────────────────────────────────────────
    PRIMARY KEY (booking_id, seat_id),
    UNIQUE KEY uq_show_seat (show_id, seat_id),   -- NO double booking!
    FOREIGN KEY (booking_id) REFERENCES Bookings(booking_id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    FOREIGN KEY (seat_id)    REFERENCES Seats(seat_id)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    FOREIGN KEY (show_id)    REFERENCES Shows(show_id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

-- 1.9 Pricing_Log (tracks dynamic price changes per show)
CREATE TABLE Pricing_Log (
    log_id       INT           AUTO_INCREMENT PRIMARY KEY,
    show_id      INT           NOT NULL,
    old_price    DECIMAL(8,2),
    new_price    DECIMAL(8,2),
    changed_at   TIMESTAMP     DEFAULT CURRENT_TIMESTAMP,
    reason       VARCHAR(200),
    FOREIGN KEY (show_id) REFERENCES Shows(show_id)
        ON DELETE CASCADE
);

-- 1.10 Cancellation_Log (required by Trigger 5.3 and must exist before triggers)
CREATE TABLE Cancellation_Log (
    log_id       INT AUTO_INCREMENT PRIMARY KEY,
    booking_id   INT,
    user_id      INT,
    show_id      INT,
    amount       DECIMAL(10,2),
    cancelled_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

-- ============================================================
-- SECTION 2: DML – SAMPLE DATA INSERTION
-- ============================================================

-- 2.1 Users
INSERT INTO Users (name, email, phone, role) VALUES
('Admin Singh',    'admin@cineplex.com',   '9000000001', 'admin'),
('Riya Sharma',    'riya@email.com',       '9111111111', 'customer'),
('Arjun Mehta',    'arjun@email.com',      '9222222222', 'customer'),
('Priya Kapoor',   'priya@email.com',      '9333333333', 'customer'),
('Rohan Verma',    'rohan@email.com',      '9444444444', 'customer'),
('Sneha Das',      'sneha@email.com',      '9555555555', 'customer'),
('Karan Patel',    'karan@email.com',      '9666666666', 'customer'),
('Ananya Gupta',   'ananya@email.com',     '9777777777', 'customer');

-- 2.2 Movies
INSERT INTO Movies (title, genre, duration, language, release_date) VALUES
('Kalki 2898 AD',     'Sci-Fi',   180, 'Telugu',  '2024-06-27'),
('Stree 2',           'Horror',   135, 'Hindi',   '2024-08-15'),
('Animal',            'Action',   201, 'Hindi',   '2023-12-01'),
('RRR',               'Action',   182, 'Telugu',  '2022-03-25'),
('Pushpa 2',          'Action',   190, 'Telugu',  '2024-12-05'),
('The Kerala Story',  'Drama',    138, 'Hindi',   '2023-05-05');

-- 2.3 Theatres
INSERT INTO Theatres (name, city) VALUES
('Cineplex Gold',   'Amritsar'),
('PVR Premium',     'Chandigarh'),
('INOX Megaplex',   'Ludhiana');

-- 2.4 Screens
INSERT INTO Screens (theatre_id, screen_name, total_seats) VALUES
(1, 'Screen A', 100),
(1, 'Screen B', 80),
(2, 'Screen 1', 120),
(2, 'Screen 2', 90),
(3, 'Audi 1',   150),
(3, 'Audi 2',   60);

-- 2.5 Seats for Screen 1 (100 seats: R01-R10 per row A-J)
INSERT INTO Seats (screen_id, seat_number, seat_type)
WITH RECURSIVE seat_gen AS (
    SELECT 1 AS row_num, 1 AS col_num
    UNION ALL
    SELECT
        CASE WHEN col_num = 10 THEN row_num + 1 ELSE row_num END,
        CASE WHEN col_num = 10 THEN 1 ELSE col_num + 1 END
    FROM seat_gen WHERE row_num <= 10
)
SELECT
    1,
    CONCAT(CHAR(64 + row_num), LPAD(col_num, 2, '0')),
    CASE
        WHEN row_num <= 3 THEN 'recliner'
        WHEN row_num <= 6 THEN 'premium'
        ELSE 'regular'
    END
FROM seat_gen WHERE row_num <= 10;

-- 2.6 Seats for Screen 2 (80 seats, rows A-H)
INSERT INTO Seats (screen_id, seat_number, seat_type)
WITH RECURSIVE seat_gen AS (
    SELECT 1 AS row_num, 1 AS col_num
    UNION ALL
    SELECT
        CASE WHEN col_num = 10 THEN row_num + 1 ELSE row_num END,
        CASE WHEN col_num = 10 THEN 1 ELSE col_num + 1 END
    FROM seat_gen WHERE row_num <= 8
)
SELECT
    2,
    CONCAT(CHAR(64 + row_num), LPAD(col_num, 2, '0')),
    CASE WHEN row_num <= 2 THEN 'premium' ELSE 'regular' END
FROM seat_gen WHERE row_num <= 8;

-- 2.7  Seats for Screen 3 – PVR Screen 1 (120 seats, rows A-L, 10 cols)
INSERT INTO Seats (screen_id, seat_number, seat_type)
WITH RECURSIVE seat_gen AS (
    SELECT 1 AS row_num, 1 AS col_num
    UNION ALL
    SELECT
        CASE WHEN col_num = 10 THEN row_num + 1 ELSE row_num END,
        CASE WHEN col_num = 10 THEN 1 ELSE col_num + 1 END
    FROM seat_gen WHERE row_num <= 12
)
SELECT
    3,
    CONCAT(CHAR(64 + row_num), LPAD(col_num, 2, '0')),
    CASE
        WHEN row_num <= 2 THEN 'recliner'
        WHEN row_num <= 5 THEN 'premium'
        ELSE 'regular'
    END
FROM seat_gen WHERE row_num <= 12;

-- 2.8  Seats for Screen 4 – PVR Screen 2 (90 seats, rows A-I, 10 cols)
INSERT INTO Seats (screen_id, seat_number, seat_type)
WITH RECURSIVE seat_gen AS (
    SELECT 1 AS row_num, 1 AS col_num
    UNION ALL
    SELECT
        CASE WHEN col_num = 10 THEN row_num + 1 ELSE row_num END,
        CASE WHEN col_num = 10 THEN 1 ELSE col_num + 1 END
    FROM seat_gen WHERE row_num <= 9
)
SELECT
    4,
    CONCAT(CHAR(64 + row_num), LPAD(col_num, 2, '0')),
    CASE
        WHEN row_num <= 2 THEN 'recliner'
        WHEN row_num <= 4 THEN 'premium'
        ELSE 'regular'
    END
FROM seat_gen WHERE row_num <= 9;

-- 2.9  Seats for Screen 5 – INOX Audi 1 (150 seats, rows A-O, 10 cols)
INSERT INTO Seats (screen_id, seat_number, seat_type)
WITH RECURSIVE seat_gen AS (
    SELECT 1 AS row_num, 1 AS col_num
    UNION ALL
    SELECT
        CASE WHEN col_num = 10 THEN row_num + 1 ELSE row_num END,
        CASE WHEN col_num = 10 THEN 1 ELSE col_num + 1 END
    FROM seat_gen WHERE row_num <= 15
)
SELECT
    5,
    CONCAT(CHAR(64 + row_num), LPAD(col_num, 2, '0')),
    CASE
        WHEN row_num <= 3 THEN 'recliner'
        WHEN row_num <= 7 THEN 'premium'
        ELSE 'regular'
    END
FROM seat_gen WHERE row_num <= 15;

-- 2.10 Seats for Screen 6 – INOX Audi 2 (60 seats, rows A-F, 10 cols)
INSERT INTO Seats (screen_id, seat_number, seat_type)
WITH RECURSIVE seat_gen AS (
    SELECT 1 AS row_num, 1 AS col_num
    UNION ALL
    SELECT
        CASE WHEN col_num = 10 THEN row_num + 1 ELSE row_num END,
        CASE WHEN col_num = 10 THEN 1 ELSE col_num + 1 END
    FROM seat_gen WHERE row_num <= 6
)
SELECT
    6,
    CONCAT(CHAR(64 + row_num), LPAD(col_num, 2, '0')),
    CASE WHEN row_num <= 2 THEN 'premium' ELSE 'regular' END
FROM seat_gen WHERE row_num <= 6;

-- 2.11 Shows (one per screen/movie combination)
INSERT INTO Shows (movie_id, screen_id, show_time, base_price) VALUES
(1, 1, '2025-08-01 10:00:00', 250.00),
(1, 1, '2025-08-01 14:00:00', 300.00),
(1, 1, '2025-08-01 18:30:00', 350.00),
(2, 2, '2025-08-01 11:00:00', 200.00),
(2, 2, '2025-08-01 15:30:00', 250.00),
(3, 3, '2025-08-02 09:00:00', 220.00),
(4, 4, '2025-08-02 13:00:00', 280.00),
(5, 5, '2025-08-03 17:00:00', 320.00),
(6, 6, '2025-08-03 20:00:00', 180.00);

-- 2.12 Sample Bookings + Booking_Seats
--     Seat IDs are resolved via subqueries on (screen_id, seat_number)
--     so this section works correctly regardless of AUTO_INCREMENT offsets.
--     All sample rows use status='confirmed' and hold_expiry far in the future.

-- ── Booking 1: user 2 books 3 recliner seats for show 1 (Screen 1 / Screen A) ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (2, 1, 750.00, 'confirmed');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 1, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 1 AND seat_number IN ('A01','A02','A03');

-- ── Booking 2: user 3 books 2 recliner seats for show 1 (Screen 1) ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (3, 1, 500.00, 'confirmed');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 1, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 1 AND seat_number IN ('A04','A05');

-- ── Booking 3: user 4 books 4 recliner seats for show 2 (Screen 2 / Screen B) ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (4, 2, 1200.00, 'confirmed');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 2, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 2 AND seat_number IN ('A01','A02','A03','A04');

-- ── Booking 4: user 5 books 2 premium seats for show 3 (Screen 1) ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (5, 3, 700.00, 'confirmed');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 3, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 1 AND seat_number IN ('D01','D02');

-- ── Booking 5: user 6 books 3 regular seats for show 4 (Screen 4 / PVR Screen 2) ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (6, 4, 600.00, 'confirmed');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 4, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 4 AND seat_number IN ('E01','E02','E03');

-- ── Booking 6: user 7 books 2 seats for show 5 (Screen 2) – later cancelled ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (7, 5, 500.00, 'cancelled');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 5, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 2 AND seat_number IN ('C01','C02');

-- ── Booking 7: user 8 books 5 regular seats for show 8 (Screen 5 / INOX Audi 1) ──
INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (8, 8, 1600.00, 'confirmed');

INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
SELECT LAST_INSERT_ID(), seat_id, 8, 'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR)
FROM Seats WHERE screen_id = 5 AND seat_number IN ('H01','H02','H03','H04','H05');

-- ============================================================
-- SECTION 3: ANALYTICAL VIEWS
-- ============================================================

-- 3.1 Seat Availability per Show
--     NOTE: Only 'confirmed' Booking_Seats rows count as occupied.
--           'held' rows that are still within hold_expiry are also
--           treated as occupied to prevent overlap during the hold window.
--           Expired 'held' rows are ignored (seat is effectively free).
CREATE OR REPLACE VIEW vw_seat_availability AS
SELECT
    s.show_id,
    m.title                                             AS movie,
    s.show_time,
    sc.screen_name,
    t.name                                              AS theatre,
    sc.total_seats,
    COUNT(bs.seat_id)                                   AS booked_seats,
    sc.total_seats - COUNT(bs.seat_id)                  AS available_seats,
    ROUND(COUNT(bs.seat_id) * 100.0 / sc.total_seats, 2) AS occupancy_pct
FROM Shows s
JOIN Movies   m  ON m.movie_id  = s.movie_id
JOIN Screens  sc ON sc.screen_id = s.screen_id
JOIN Theatres t  ON t.theatre_id = sc.theatre_id
LEFT JOIN Booking_Seats bs ON bs.show_id = s.show_id
                           -- count confirmed seats AND active (non-expired) held seats
                           AND (bs.status = 'confirmed'
                                OR (bs.status = 'held' AND bs.hold_expiry > NOW()))
LEFT JOIN Bookings       b  ON b.booking_id = bs.booking_id
                           AND b.status IN ('confirmed','held')
GROUP BY s.show_id, m.title, s.show_time, sc.screen_name, t.name, sc.total_seats;

-- 3.2 Revenue per Show
CREATE OR REPLACE VIEW vw_show_revenue AS
SELECT
    s.show_id,
    m.title                        AS movie,
    s.show_time,
    t.name                         AS theatre,
    COUNT(b.booking_id)            AS total_bookings,
    COALESCE(SUM(b.total_amount), 0) AS total_revenue
FROM Shows s
JOIN Movies   m ON m.movie_id  = s.movie_id
JOIN Screens  sc ON sc.screen_id = s.screen_id
JOIN Theatres t  ON t.theatre_id = sc.theatre_id
LEFT JOIN Bookings b ON b.show_id = s.show_id AND b.status = 'confirmed'
GROUP BY s.show_id, m.title, s.show_time, t.name;

-- 3.3 Revenue per Movie
CREATE OR REPLACE VIEW vw_movie_revenue AS
SELECT
    m.movie_id,
    m.title,
    m.genre,
    COUNT(DISTINCT s.show_id)         AS total_shows,
    COUNT(DISTINCT b.booking_id)      AS total_bookings,
    COALESCE(SUM(b.total_amount), 0)  AS total_revenue
FROM Movies m
LEFT JOIN Shows    s ON s.movie_id   = m.movie_id
LEFT JOIN Bookings b ON b.show_id    = s.show_id AND b.status = 'confirmed'
GROUP BY m.movie_id, m.title, m.genre;

-- 3.4 Customer Booking Summary
CREATE OR REPLACE VIEW vw_customer_summary AS
SELECT
    u.user_id,
    u.name,
    u.email,
    COUNT(b.booking_id)            AS total_bookings,
    COALESCE(SUM(b.total_amount), 0) AS total_spent
FROM Users u
LEFT JOIN Bookings b ON b.user_id = u.user_id AND b.status = 'confirmed'
WHERE u.role = 'customer'
GROUP BY u.user_id, u.name, u.email;

-- 3.5 Real-Time Seat Availability (synopsis requirement)
--     Dynamically computes which seats are free right now:
--       • Excludes seats with status='confirmed'
--       • Excludes seats with status='held' where hold_expiry > NOW()
--       • Automatically includes seats whose hold has expired (they're free again)
CREATE OR REPLACE VIEW Available_Seats AS
SELECT
    s.seat_id,
    s.seat_number,
    s.seat_type,
    sh.show_id,
    sh.show_time,
    m.title AS movie
FROM Seats s
JOIN Shows sh  ON s.screen_id = sh.screen_id
JOIN Movies m  ON m.movie_id  = sh.movie_id
WHERE s.seat_id NOT IN (
    SELECT seat_id
    FROM   Booking_Seats
    WHERE  show_id = sh.show_id
      AND  status IN ('held', 'confirmed')
      AND  (hold_expiry IS NULL OR hold_expiry > NOW())
);

-- ============================================================
-- SECTION 4: STORED PROCEDURES
-- ============================================================

DELIMITER $$

-- ──────────────────────────────────────────────────────────────
-- 4.0  HELPER: fn_seat_type_multiplier
--      Returns the price multiplier for each seat type:
--        regular   → 1.00× (no change)
--        premium   → 1.25× (+25 %)
--        recliner  → 1.60× (+60 %)
--      Used inside sp_hold_seats and sp_book_tickets so that
--      all pricing paths apply consistent seat-type adjustments.
-- ──────────────────────────────────────────────────────────────
CREATE FUNCTION fn_seat_type_multiplier(p_seat_type VARCHAR(20))
RETURNS DECIMAL(4,2)
DETERMINISTIC
NO SQL
BEGIN
    RETURN CASE p_seat_type
        WHEN 'recliner' THEN 1.60
        WHEN 'premium'  THEN 1.25
        ELSE                 1.00   -- 'regular'
    END;
END$$

-- ──────────────────────────────────────────────────────────────
-- 4.1  sp_hold_seats
--      Places a 10-minute HOLD on the requested seats so no
--      other session can claim them while the user completes
--      payment.  Uses SELECT ... FOR UPDATE to lock the show row
--      and prevent race conditions.
--
--      Flow:
--        1. START TRANSACTION
--        2. Lock the show row (FOR UPDATE) → serializes concurrent holds
--        3. Purge expired holds for this show (frees stale UNIQUE slots)
--        4. Calculate dynamic price (occupancy + peak-hour + seat-type)
--        5. Create a 'held' Booking record
--        6. Insert Booking_Seats rows with status='held' and
--           hold_expiry = NOW() + 10 minutes
--        7. COMMIT (or ROLLBACK on any error, e.g. seat already held)
--
--      IN  p_user_id  – the customer requesting the hold
--      IN  p_show_id  – the show being booked
--      IN  p_seat_ids – comma-separated seat_id values
--      OUT p_booking_id – new booking_id (-1 on failure)
--      OUT p_message    – human-readable outcome
-- ──────────────────────────────────────────────────────────────
CREATE PROCEDURE sp_hold_seats(
    IN  p_user_id    INT,
    IN  p_show_id    INT,
    IN  p_seat_ids   TEXT,
    OUT p_booking_id INT,
    OUT p_message    VARCHAR(500)
)
BEGIN
    DECLARE v_seat_id        INT;
    DECLARE v_seat_count     INT     DEFAULT 0;
    DECLARE v_total_amount   DECIMAL(10,2) DEFAULT 0;
    DECLARE v_base_price     DECIMAL(8,2);
    DECLARE v_show_time      DATETIME;
    DECLARE v_occupancy      DECIMAL(5,2);
    DECLARE v_peak_mult      DECIMAL(4,2) DEFAULT 1.00;
    DECLARE v_occ_mult       DECIMAL(4,2) DEFAULT 1.00;
    DECLARE v_seat_type      ENUM('regular','premium','recliner');
    DECLARE v_type_mult      DECIMAL(4,2);
    DECLARE v_seat_price     DECIMAL(10,2);
    DECLARE v_pos            INT     DEFAULT 1;
    DECLARE v_len            INT;
    DECLARE v_next           INT;

    -- On any SQL error, roll back immediately and signal failure
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET p_booking_id = -1;
        SET p_message    = 'Hold failed: seat already held/booked, or invalid input. '
                           'Try again in a few minutes after the hold expires.';
    END;

    START TRANSACTION;

    -- ── STEP 1: Lock the show row to serialize concurrent hold requests ──
    --   FOR UPDATE acquires an exclusive row lock so two sessions cannot
    --   both read 'seat available' and both proceed with a hold.
    SELECT base_price, show_time
    INTO   v_base_price, v_show_time
    FROM   Shows
    WHERE  show_id = p_show_id
    FOR UPDATE;

    -- ── STEP 2: Purge expired holds for this show ────────────────────────
    --   Deleting expired Booking_Seats rows first frees the UNIQUE slot
    --   so the new hold can be inserted without a duplicate-key error.
    DELETE bs
    FROM   Booking_Seats bs
    JOIN   Bookings      b  ON b.booking_id = bs.booking_id
    WHERE  bs.show_id   = p_show_id
      AND  bs.status    = 'held'
      AND  bs.hold_expiry < NOW();

    -- Also mark parent bookings as cancelled when all their held seats expire
    UPDATE Bookings
    SET    status = 'cancelled'
    WHERE  status  = 'held'
      AND  show_id = p_show_id
      AND  booking_id NOT IN (
               SELECT DISTINCT booking_id FROM Booking_Seats WHERE show_id = p_show_id
           );

    -- ── STEP 3: Calculate dynamic price ─────────────────────────────────
    --   a) Occupancy-based surcharge (computed AFTER purging expired holds)
    SELECT occupancy_pct
    INTO   v_occupancy
    FROM   vw_seat_availability
    WHERE  show_id = p_show_id;

    SET v_occ_mult = CASE
        WHEN v_occupancy >= 80 THEN 1.30   -- +30 % when >80 % full
        WHEN v_occupancy >= 50 THEN 1.15   -- +15 % when >50 % full
        ELSE                        1.00
    END;

    --   b) Peak-hour surcharge: evening shows (17:00–23:59) get +20 %
    SET v_peak_mult = CASE
        WHEN HOUR(v_show_time) >= 17 THEN 1.20
        ELSE                              1.00
    END;

    -- ── STEP 4: Create the parent Booking row in 'held' state ────────────
    INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (p_user_id, p_show_id, 0, 'held');

    SET p_booking_id = LAST_INSERT_ID();
    SET v_len        = CHAR_LENGTH(p_seat_ids);

    -- ── STEP 5: Parse seat IDs and insert one Booking_Seats row each ─────
    WHILE v_pos <= v_len DO
        SET v_next = LOCATE(',', p_seat_ids, v_pos);
        IF v_next = 0 THEN SET v_next = v_len + 1; END IF;

        SET v_seat_id = CAST(
            SUBSTRING(p_seat_ids, v_pos, v_next - v_pos) AS UNSIGNED
        );
        SET v_pos = v_next + 1;

        -- Look up seat type to apply the seat-type multiplier
        SELECT seat_type
        INTO   v_seat_type
        FROM   Seats
        WHERE  seat_id = v_seat_id;

        SET v_type_mult  = fn_seat_type_multiplier(v_seat_type);

        -- Final per-seat price = base × occupancy_mult × peak_mult × seat_type_mult
        SET v_seat_price = ROUND(v_base_price * v_occ_mult * v_peak_mult * v_type_mult, 2);

        -- Insert with status='held' and hold_expiry 10 minutes from now.
        -- The UNIQUE KEY (show_id, seat_id) will raise an error here if the
        -- seat is already held or confirmed → triggers the EXIT HANDLER.
        INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
        VALUES (p_booking_id, v_seat_id, p_show_id, 'held',
                DATE_ADD(NOW(), INTERVAL 10 MINUTE));

        SET v_total_amount = v_total_amount + v_seat_price;
        SET v_seat_count   = v_seat_count   + 1;
    END WHILE;

    -- ── STEP 6: Update the booking total ────────────────────────────────
    UPDATE Bookings
    SET    total_amount = v_total_amount
    WHERE  booking_id   = p_booking_id;

    COMMIT;

    SET p_message = CONCAT(
        'Seats held for 10 minutes! Booking ID: ', p_booking_id,
        ' | Seats: ', v_seat_count,
        ' | Amount: ₹', v_total_amount,
        ' | Hold expires at: ', DATE_FORMAT(DATE_ADD(NOW(), INTERVAL 10 MINUTE),
                                            '%Y-%m-%d %H:%i:%s')
    );
END$$

-- ──────────────────────────────────────────────────────────────
-- 4.2  sp_confirm_booking
--      Confirms a previously held booking after the user
--      completes payment.
--
--      Rules (ACID):
--        • Only 'held' bookings whose hold has NOT yet expired
--          can be confirmed.  Expired holds must go through
--          sp_hold_seats again.
--        • Uses FOR UPDATE to prevent a double-confirmation race.
--        • Atomically flips both Booking.status and all
--          Booking_Seats.status from 'held' → 'confirmed'.
--
--      IN  p_booking_id – booking to confirm
--      IN  p_user_id    – must match the booking owner
--      OUT p_message    – outcome description
-- ──────────────────────────────────────────────────────────────
CREATE PROCEDURE sp_confirm_booking(
    IN  p_booking_id INT,
    IN  p_user_id    INT,
    OUT p_message    VARCHAR(300)
)
BEGIN
    DECLARE v_booking_status VARCHAR(20);
    DECLARE v_expired_count  INT DEFAULT 0;
    DECLARE v_total          DECIMAL(10,2);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET p_message = 'Confirmation failed due to a database error.';
    END;

    START TRANSACTION;

    -- Lock the booking row exclusively so no other session can confirm
    -- or cancel it simultaneously (prevents double-confirm race condition)
    SELECT status, total_amount
    INTO   v_booking_status, v_total
    FROM   Bookings
    WHERE  booking_id = p_booking_id
      AND  user_id    = p_user_id
    FOR UPDATE;

    -- Guard: booking must belong to this user and exist
    IF v_booking_status IS NULL THEN
        SET p_message = 'Booking not found for this user.';
        ROLLBACK;

    -- Guard: only 'held' bookings can be confirmed
    ELSEIF v_booking_status <> 'held' THEN
        SET p_message = CONCAT('Cannot confirm: booking is already "',
                               v_booking_status, '".');
        ROLLBACK;

    ELSE
        -- Check whether any held seat has already expired
        SELECT COUNT(*)
        INTO   v_expired_count
        FROM   Booking_Seats
        WHERE  booking_id  = p_booking_id
          AND  status      = 'held'
          AND  hold_expiry < NOW();

        IF v_expired_count > 0 THEN
            -- Hold window has passed → cancel the booking and free the seats
            DELETE FROM Booking_Seats WHERE booking_id = p_booking_id;
            UPDATE Bookings SET status = 'cancelled' WHERE booking_id = p_booking_id;
            COMMIT;
            SET p_message = CONCAT(
                'Confirmation failed: hold for booking ', p_booking_id,
                ' has expired. Please start a new hold and complete payment within 10 minutes.'
            );
        ELSE
            -- All seats are still within their hold window → confirm
            UPDATE Booking_Seats
            SET    status = 'confirmed',
                   hold_expiry = DATE_ADD(NOW(), INTERVAL 1 YEAR)  -- effectively permanent
            WHERE  booking_id = p_booking_id;

            UPDATE Bookings
            SET    status = 'confirmed'
            WHERE  booking_id = p_booking_id;

            COMMIT;
            SET p_message = CONCAT(
                'Booking ', p_booking_id, ' confirmed! ',
                'Total charged: ₹', v_total, '. Enjoy the show!'
            );
        END IF;
    END IF;
END$$

-- ──────────────────────────────────────────────────────────────
-- 4.3  sp_expire_held_seats  (maintenance procedure)
--      Cleans up globally expired holds across all shows.
--      Should be scheduled via MySQL Event Scheduler or called
--      periodically (e.g. every 5 minutes) by the application.
--
--      Actions:
--        1. Delete expired Booking_Seats rows (frees UNIQUE slots)
--        2. Mark parent Bookings with no remaining seats as 'cancelled'
-- ──────────────────────────────────────────────────────────────
CREATE PROCEDURE sp_expire_held_seats()
BEGIN
    -- Remove all Booking_Seats rows whose hold window has passed
    DELETE bs
    FROM   Booking_Seats bs
    WHERE  bs.status      = 'held'
      AND  bs.hold_expiry < NOW();

    -- Cancel parent Booking records that now have zero associated seats
    UPDATE Bookings b
    SET    b.status = 'cancelled'
    WHERE  b.status = 'held'
      AND  NOT EXISTS (
               SELECT 1 FROM Booking_Seats bs2
               WHERE bs2.booking_id = b.booking_id
           );
END$$

-- ──────────────────────────────────────────────────────────────
-- 4.4  sp_book_tickets  (legacy / convenience wrapper)
--      Creates a booking directly in 'confirmed' state in a
--      single step (skips the hold phase).  Useful for admin
--      or counter-booking scenarios.
--      Preserves the original procedure signature exactly.
--      Uses SELECT ... FOR UPDATE to prevent race conditions.
-- ──────────────────────────────────────────────────────────────
CREATE PROCEDURE sp_book_tickets(
    IN  p_user_id    INT,
    IN  p_show_id    INT,
    IN  p_seat_ids   TEXT,           -- comma-separated seat IDs
    OUT p_booking_id INT,
    OUT p_message    VARCHAR(500)
)
BEGIN
    DECLARE v_seat_id      INT;
    DECLARE v_seat_count   INT     DEFAULT 0;
    DECLARE v_total_amount DECIMAL(10,2) DEFAULT 0;
    DECLARE v_base_price   DECIMAL(8,2);
    DECLARE v_show_time    DATETIME;
    DECLARE v_occupancy    DECIMAL(5,2);
    DECLARE v_occ_mult     DECIMAL(4,2) DEFAULT 1.00;
    DECLARE v_peak_mult    DECIMAL(4,2) DEFAULT 1.00;
    DECLARE v_seat_type    ENUM('regular','premium','recliner');
    DECLARE v_type_mult    DECIMAL(4,2);
    DECLARE v_seat_price   DECIMAL(10,2);
    DECLARE v_old_price    DECIMAL(8,2);
    DECLARE v_new_price    DECIMAL(8,2);
    DECLARE v_pos          INT     DEFAULT 1;
    DECLARE v_len          INT;
    DECLARE v_next         INT;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET p_booking_id = -1;
        SET p_message = 'Booking failed: seat already booked or invalid input.';
    END;

    START TRANSACTION;

    -- Lock the show row to serialize concurrent direct bookings
    SELECT base_price, show_time
    INTO   v_base_price, v_show_time
    FROM   Shows
    WHERE  show_id = p_show_id
    FOR UPDATE;

    -- Purge any expired holds before calculating occupancy
    DELETE bs
    FROM   Booking_Seats bs
    WHERE  bs.show_id    = p_show_id
      AND  bs.status     = 'held'
      AND  bs.hold_expiry < NOW();

    -- Dynamic pricing: occupancy-based surcharge
    SELECT occupancy_pct INTO v_occupancy
    FROM   vw_seat_availability WHERE show_id = p_show_id;

    SET v_occ_mult = CASE
        WHEN v_occupancy >= 80 THEN 1.30
        WHEN v_occupancy >= 50 THEN 1.15
        ELSE                        1.00
    END;

    -- Peak-hour surcharge: evening shows (17:00 onwards) get +20 %
    SET v_peak_mult = CASE
        WHEN HOUR(v_show_time) >= 17 THEN 1.20
        ELSE                              1.00
    END;

    -- Create the confirmed Booking header
    INSERT INTO Bookings (user_id, show_id, total_amount, status)
    VALUES (p_user_id, p_show_id, 0, 'confirmed');

    SET p_booking_id = LAST_INSERT_ID();
    SET v_len        = CHAR_LENGTH(p_seat_ids);

    -- Parse seat IDs and insert Booking_Seats rows
    WHILE v_pos <= v_len DO
        SET v_next = LOCATE(',', p_seat_ids, v_pos);
        IF v_next = 0 THEN SET v_next = v_len + 1; END IF;

        SET v_seat_id = CAST(
            SUBSTRING(p_seat_ids, v_pos, v_next - v_pos) AS UNSIGNED
        );
        SET v_pos = v_next + 1;

        -- Get seat type and its price multiplier
        SELECT seat_type
        INTO   v_seat_type
        FROM   Seats WHERE seat_id = v_seat_id;

        SET v_type_mult  = fn_seat_type_multiplier(v_seat_type);

        -- Final per-seat price = base × occupancy_mult × peak_mult × type_mult
        SET v_seat_price = ROUND(v_base_price * v_occ_mult * v_peak_mult * v_type_mult, 2);

        -- Confirm immediately (status='confirmed', expiry far in future)
        INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
        VALUES (p_booking_id, v_seat_id, p_show_id, 'confirmed',
                DATE_ADD(NOW(), INTERVAL 1 YEAR));

        SET v_total_amount = v_total_amount + v_seat_price;
        SET v_seat_count   = v_seat_count   + 1;
    END WHILE;

    -- Update the booking total
    UPDATE Bookings SET total_amount = v_total_amount WHERE booking_id = p_booking_id;

    -- Log price change if the effective price differs from the stored base
    SET v_old_price = v_base_price;
    SET v_new_price = ROUND(v_base_price * v_occ_mult * v_peak_mult, 2);

    IF v_new_price <> v_old_price THEN
        UPDATE Shows SET base_price = v_new_price WHERE show_id = p_show_id;
        INSERT INTO Pricing_Log (show_id, old_price, new_price, reason)
        VALUES (p_show_id, v_old_price, v_new_price,
                CONCAT('Direct booking: occ=', v_occupancy, '%, peak_mult=', v_peak_mult));
    END IF;

    COMMIT;

    SET p_message = CONCAT(
        'Booking confirmed! ID: ', p_booking_id,
        ' | Seats: ', v_seat_count,
        ' | Amount: ₹', v_total_amount,
        ' (base: ₹', v_base_price,
        ', occ_mult: ×', v_occ_mult,
        ', peak_mult: ×', v_peak_mult, ')'
    );
END$$

-- ──────────────────────────────────────────────────────────────
-- 4.5  sp_cancel_booking  (original – preserved intact)
--      Cancels a confirmed booking with time-based refund policy.
-- ──────────────────────────────────────────────────────────────
CREATE PROCEDURE sp_cancel_booking(
    IN  p_booking_id INT,
    IN  p_user_id    INT,
    OUT p_refund     DECIMAL(10,2),
    OUT p_message    VARCHAR(200)
)
BEGIN
    DECLARE v_status       VARCHAR(20);
    DECLARE v_total        DECIMAL(10,2);
    DECLARE v_show_time    DATETIME;
    DECLARE v_hours_left   DECIMAL(10,2);
    DECLARE v_refund_pct   DECIMAL(5,2);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET p_refund  = 0;
        SET p_message = 'Cancellation failed due to a database error.';
    END;

    START TRANSACTION;

    SELECT b.status, b.total_amount, s.show_time
    INTO   v_status, v_total, v_show_time
    FROM   Bookings b
    JOIN   Shows    s ON s.show_id = b.show_id
    WHERE  b.booking_id = p_booking_id AND b.user_id = p_user_id
    FOR UPDATE;

    IF v_status IS NULL THEN
        SET p_message = 'Booking not found for this user.';
        SET p_refund  = 0;
        ROLLBACK;
    ELSEIF v_status = 'cancelled' THEN
        SET p_message = 'Booking is already cancelled.';
        SET p_refund  = 0;
        ROLLBACK;
    ELSE
        SET v_hours_left = TIMESTAMPDIFF(MINUTE, NOW(), v_show_time) / 60.0;

        -- Refund policy
        SET v_refund_pct = CASE
            WHEN v_hours_left > 24 THEN 1.00   -- Full refund
            WHEN v_hours_left > 4  THEN 0.50   -- 50 % refund
            ELSE                        0.00   -- No refund
        END;

        SET p_refund = ROUND(v_total * v_refund_pct, 2);

        UPDATE Bookings SET status = 'cancelled' WHERE booking_id = p_booking_id;

        -- Free up seats (both confirmed and held)
        DELETE FROM Booking_Seats WHERE booking_id = p_booking_id;

        COMMIT;
        SET p_message = CONCAT('Booking ', p_booking_id, ' cancelled. ',
                               'Refund: ₹', p_refund,
                               ' (', ROUND(v_refund_pct * 100), '% of ₹', v_total, ')');
    END IF;
END$$

-- 4.6 Get Available Seats for a Show
--     (original – preserved; now excludes active held seats too)
CREATE PROCEDURE sp_get_available_seats(IN p_show_id INT)
BEGIN
    SELECT
        se.seat_id,
        se.seat_number,
        se.seat_type,
        sc.screen_name,
        CASE
            WHEN bs.seat_id IS NULL                               THEN 'Available'
            WHEN bs.status = 'confirmed'                          THEN 'Booked'
            WHEN bs.status = 'held' AND bs.hold_expiry > NOW()   THEN 'Held'
            ELSE 'Available'   -- hold expired, treat as free
        END AS availability,
        -- Show expiry time for held seats so the UI can display a countdown
        CASE WHEN bs.status = 'held' AND bs.hold_expiry > NOW()
             THEN bs.hold_expiry
             ELSE NULL
        END AS hold_expires_at
    FROM Shows   sh
    JOIN Screens sc ON sc.screen_id = sh.screen_id
    JOIN Seats   se ON se.screen_id = sc.screen_id
    LEFT JOIN Booking_Seats bs ON bs.seat_id = se.seat_id
                               AND bs.show_id = p_show_id
    WHERE sh.show_id = p_show_id
    ORDER BY se.seat_number;
END$$

-- 4.7 Show Revenue Report (original – preserved)
CREATE PROCEDURE sp_revenue_report(IN p_movie_id INT)
BEGIN
    SELECT
        sr.show_id,
        sr.show_time,
        sr.theatre,
        sr.total_bookings,
        sr.total_revenue,
        sa.occupancy_pct
    FROM vw_show_revenue    sr
    JOIN vw_seat_availability sa USING (show_id)
    JOIN Shows s USING (show_id)
    WHERE s.movie_id = p_movie_id
    ORDER BY sr.total_revenue DESC;
END$$

DELIMITER ;

-- ============================================================
-- SECTION 5: TRIGGERS
-- ============================================================

DELIMITER $$

-- ──────────────────────────────────────────────────────────────
-- 5.1  trg_dynamic_price_after_booking
--      Fires AFTER each seat is inserted into Booking_Seats.
--      Re-evaluates occupancy and peak-hour conditions and
--      updates Shows.base_price + writes to Pricing_Log when
--      the price band changes.
--
--      NOTE: The trigger operates on the post-insert state,
--      meaning the newly inserted seat is already counted in
--      vw_seat_availability, giving an accurate live occupancy.
-- ──────────────────────────────────────────────────────────────
CREATE TRIGGER trg_dynamic_price_after_booking
AFTER INSERT ON Booking_Seats
FOR EACH ROW
BEGIN
    DECLARE v_occupancy    DECIMAL(5,2);
    DECLARE v_old_price    DECIMAL(8,2);
    DECLARE v_new_price    DECIMAL(8,2);
    DECLARE v_show_time    DATETIME;
    DECLARE v_peak_mult    DECIMAL(4,2) DEFAULT 1.00;
    DECLARE v_occ_mult     DECIMAL(4,2) DEFAULT 1.00;

    -- Only update pricing for confirmed seat inserts to avoid
    -- premature price bumps during the hold phase
    IF NEW.status = 'confirmed' THEN

        SELECT occupancy_pct INTO v_occupancy
        FROM   vw_seat_availability WHERE show_id = NEW.show_id;

        SELECT base_price, show_time
        INTO   v_old_price, v_show_time
        FROM   Shows WHERE show_id = NEW.show_id;

        -- Occupancy multiplier
        SET v_occ_mult = CASE
            WHEN v_occupancy >= 80 THEN 1.30
            WHEN v_occupancy >= 50 THEN 1.15
            ELSE                        1.00
        END;

        -- Peak-hour multiplier (evening shows from 17:00)
        SET v_peak_mult = CASE
            WHEN HOUR(v_show_time) >= 17 THEN 1.20
            ELSE                              1.00
        END;

        SET v_new_price = ROUND(v_old_price * v_occ_mult * v_peak_mult, 2);

        -- Only log and update when the price actually changes
        IF v_new_price <> v_old_price THEN
            UPDATE Shows SET base_price = v_new_price WHERE show_id = NEW.show_id;
            INSERT INTO Pricing_Log (show_id, old_price, new_price, reason)
            VALUES (NEW.show_id, v_old_price, v_new_price,
                    CONCAT('Auto-adjusted: occupancy=', v_occupancy,
                           '%, peak_mult=×', v_peak_mult));
        END IF;

    END IF;
END$$

-- ──────────────────────────────────────────────────────────────
-- 5.2  trg_prevent_past_show_booking
--      Rejects any booking (held or confirmed) for a show
--      whose start time is in the past.
-- ──────────────────────────────────────────────────────────────
CREATE TRIGGER trg_prevent_past_show_booking
BEFORE INSERT ON Bookings
FOR EACH ROW
BEGIN
    DECLARE v_show_time DATETIME;
    SELECT show_time INTO v_show_time FROM Shows WHERE show_id = NEW.show_id;
    IF v_show_time < NOW() THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Cannot book tickets for a show that has already started or passed.';
    END IF;
END$$

-- ──────────────────────────────────────────────────────────────
-- 5.3  trg_log_cancellation
--      Appends a row to Cancellation_Log whenever a booking
--      transitions from 'confirmed' → 'cancelled'.
--      (Held → cancelled transitions are not revenue events,
--       so they are deliberately excluded.)
-- ──────────────────────────────────────────────────────────────
CREATE TRIGGER trg_log_cancellation
AFTER UPDATE ON Bookings
FOR EACH ROW
BEGIN
    IF NEW.status = 'cancelled' AND OLD.status = 'confirmed' THEN
        INSERT INTO Cancellation_Log (booking_id, user_id, show_id, amount)
        VALUES (OLD.booking_id, OLD.user_id, OLD.show_id, OLD.total_amount);
    END IF;
END$$

-- ──────────────────────────────────────────────────────────────
-- 5.4  trg_prevent_double_booking  (synopsis requirement)
--      Acts as a second safety layer (in addition to the UNIQUE
--      constraint) to block double-booking with a clear error.
--      Synopsis states: "Automated seat blocking using triggers"
--
--      Fires BEFORE INSERT on Booking_Seats.
--      Raises SQLSTATE '45000' if the seat is already held or
--      confirmed for the same show (even with an active hold_expiry).
-- ──────────────────────────────────────────────────────────────
CREATE TRIGGER trg_prevent_double_booking
BEFORE INSERT ON Booking_Seats
FOR EACH ROW
BEGIN
    IF EXISTS (
        SELECT 1
        FROM   Booking_Seats
        WHERE  show_id     = NEW.show_id
          AND  seat_id     = NEW.seat_id
          AND  status      IN ('held', 'confirmed')
          AND  (hold_expiry IS NULL OR hold_expiry > NOW())
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Seat already held or booked for this show. Please choose another seat.';
    END IF;
END$$

DELIMITER ;

-- ============================================================
-- SECTION 6: STORED FUNCTIONS
-- ============================================================

DELIMITER $$

-- ──────────────────────────────────────────────────────────────
-- 6.1  fn_dynamic_price
--      Returns the effective price for a show considering
--      current occupancy AND peak-hour band.
--      Seat-type multipliers are NOT applied here because the
--      price varies per seat; use fn_seat_type_multiplier()
--      on top of this value for per-seat calculations.
-- ──────────────────────────────────────────────────────────────
CREATE FUNCTION fn_dynamic_price(p_show_id INT)
RETURNS DECIMAL(8,2)
DETERMINISTIC
READS SQL DATA
BEGIN
    DECLARE v_base_price DECIMAL(8,2);
    DECLARE v_occupancy  DECIMAL(5,2);
    DECLARE v_show_time  DATETIME;
    DECLARE v_occ_mult   DECIMAL(4,2) DEFAULT 1.00;
    DECLARE v_peak_mult  DECIMAL(4,2) DEFAULT 1.00;

    SELECT base_price, show_time
    INTO   v_base_price, v_show_time
    FROM   Shows WHERE show_id = p_show_id;

    SELECT occupancy_pct INTO v_occupancy
    FROM   vw_seat_availability WHERE show_id = p_show_id;

    -- Occupancy-based multiplier
    SET v_occ_mult = CASE
        WHEN v_occupancy >= 80 THEN 1.30
        WHEN v_occupancy >= 50 THEN 1.15
        ELSE                        1.00
    END;

    -- Peak-hour multiplier
    SET v_peak_mult = CASE
        WHEN HOUR(v_show_time) >= 17 THEN 1.20
        ELSE                              1.00
    END;

    RETURN ROUND(v_base_price * v_occ_mult * v_peak_mult, 2);
END$$

-- ──────────────────────────────────────────────────────────────
-- 6.2  Calculate_Price  (synopsis requirement – dynamic pricing function)
--      Standalone function that calculates the effective ticket
--      price for a show based on live occupancy.
--      Synopsis states: "Functions: Dynamic pricing calculation"
--
--      Logic:
--        • >80% occupancy  → base × 1.5  (high demand surge)
--        • >50% occupancy  → base × 1.2  (moderate demand)
--        • Otherwise       → base price  (standard rate)
--
--      IN  p_show_id  – the show to price
--      RETURNS DECIMAL(8,2) – the calculated ticket price
-- ──────────────────────────────────────────────────────────────
DELIMITER $$

CREATE FUNCTION Calculate_Price(p_show_id INT)
RETURNS DECIMAL(8,2)
DETERMINISTIC
READS SQL DATA
BEGIN
    DECLARE v_total   INT;
    DECLARE v_booked  INT;
    DECLARE v_occ     DECIMAL(5,2);
    DECLARE v_base    DECIMAL(8,2);

    -- Total seats for this show's screen
    SELECT COUNT(*) INTO v_total
    FROM   Seats s
    JOIN   Shows sh ON s.screen_id = sh.screen_id
    WHERE  sh.show_id = p_show_id;

    -- Currently confirmed (sold) seats
    SELECT COUNT(*) INTO v_booked
    FROM   Booking_Seats
    WHERE  show_id = p_show_id
      AND  status  = 'confirmed';

    -- Occupancy ratio (0.00 – 1.00)
    SET v_occ = IF(v_total = 0, 0, v_booked / v_total);

    -- Current base price from Shows table
    SELECT base_price INTO v_base
    FROM   Shows WHERE show_id = p_show_id;

    -- Tiered surge pricing
    IF    v_occ > 0.8 THEN RETURN ROUND(v_base * 1.5, 2);
    ELSEIF v_occ > 0.5 THEN RETURN ROUND(v_base * 1.2, 2);
    ELSE                    RETURN v_base;
    END IF;
END$$

DELIMITER ;

-- ============================================================
-- SECTION 7: ANALYTICAL SQL QUERIES
-- ============================================================

-- Q1: All movies with current seat availability
SELECT * FROM vw_seat_availability ORDER BY occupancy_pct DESC;

-- Q2: Revenue ranking of movies (Window Function)
SELECT
    movie_id, title, genre, total_revenue,
    RANK()        OVER (ORDER BY total_revenue DESC) AS revenue_rank,
    DENSE_RANK()  OVER (ORDER BY total_bookings DESC) AS booking_rank
FROM vw_movie_revenue;

-- Q3: Peak demand shows (top 3 by occupancy)
SELECT show_id, movie, show_time, theatre, occupancy_pct
FROM   vw_seat_availability
ORDER  BY occupancy_pct DESC
LIMIT  3;

-- Q3b: Peak-Demand Show Ranking using Window Functions (synopsis requirement)
--      Synopsis states: "Identification of peak-demand shows"
--      Uses RANK() window function to order all shows by booking volume.
SELECT
    show_id,
    COUNT(seat_id)                                    AS confirmed_bookings,
    RANK()       OVER (ORDER BY COUNT(seat_id) DESC)  AS demand_rank,
    DENSE_RANK() OVER (ORDER BY COUNT(seat_id) DESC)  AS demand_dense_rank
FROM  Booking_Seats
WHERE status = 'confirmed'
GROUP BY show_id
ORDER BY demand_rank;

-- Q4: Seats booked per show type breakdown
SELECT
    sh.show_id,
    m.title,
    se.seat_type,
    COUNT(bs.seat_id) AS seats_booked
FROM Shows sh
JOIN Movies   m  ON m.movie_id  = sh.movie_id
JOIN Screens  sc ON sc.screen_id = sh.screen_id
JOIN Seats    se ON se.screen_id = sc.screen_id
JOIN Booking_Seats bs ON bs.seat_id = se.seat_id AND bs.show_id = sh.show_id
JOIN Bookings b  ON b.booking_id = bs.booking_id AND b.status = 'confirmed'
GROUP BY sh.show_id, m.title, se.seat_type
ORDER BY sh.show_id, se.seat_type;

-- Q5: Customer spending leaderboard
SELECT
    user_id, name, total_bookings, total_spent,
    RANK() OVER (ORDER BY total_spent DESC) AS spending_rank
FROM vw_customer_summary;

-- Q6: Shows with no bookings yet
SELECT s.show_id, m.title, s.show_time, t.name AS theatre
FROM Shows s
JOIN Movies   m ON m.movie_id  = s.movie_id
JOIN Screens  sc ON sc.screen_id = s.screen_id
JOIN Theatres t  ON t.theatre_id = sc.theatre_id
WHERE s.show_id NOT IN (SELECT DISTINCT show_id FROM Bookings WHERE status = 'confirmed');

-- Q7: Revenue by theatre
SELECT
    t.theatre_id,
    t.name        AS theatre,
    t.city,
    COALESCE(SUM(b.total_amount), 0) AS total_revenue,
    COUNT(DISTINCT b.booking_id)     AS total_bookings
FROM Theatres t
JOIN Screens  sc ON sc.theatre_id = t.theatre_id
JOIN Shows    sh ON sh.screen_id  = sc.screen_id
LEFT JOIN Bookings b ON b.show_id = sh.show_id AND b.status = 'confirmed'
GROUP BY t.theatre_id, t.name, t.city
ORDER BY total_revenue DESC;

-- Q8: Dynamic price for each upcoming show (occupancy + peak-hour combined)
SELECT
    s.show_id,
    m.title,
    s.show_time,
    s.base_price                     AS current_base_price,
    fn_dynamic_price(s.show_id)      AS dynamic_price,
    sa.occupancy_pct,
    CASE WHEN HOUR(s.show_time) >= 17 THEN 'Yes' ELSE 'No' END AS is_peak_hour
FROM Shows s
JOIN Movies m ON m.movie_id = s.movie_id
JOIN vw_seat_availability sa ON sa.show_id = s.show_id
ORDER BY s.show_time;

-- Q9: All pricing changes logged
SELECT
    pl.log_id,
    m.title,
    pl.old_price,
    pl.new_price,
    pl.reason,
    pl.changed_at
FROM Pricing_Log pl
JOIN Shows  s ON s.show_id  = pl.show_id
JOIN Movies m ON m.movie_id = s.movie_id
ORDER BY pl.changed_at DESC;

-- Q10: Cancellation summary
SELECT
    cl.*,
    u.name AS customer_name,
    m.title AS movie
FROM Cancellation_Log cl
JOIN Users   u ON u.user_id  = cl.user_id
JOIN Shows   s ON s.show_id  = cl.show_id
JOIN Movies  m ON m.movie_id = s.movie_id;

-- Q11: Currently held seats (active holds not yet expired)
SELECT
    bs.booking_id,
    bs.seat_id,
    se.seat_number,
    se.seat_type,
    bs.show_id,
    m.title         AS movie,
    u.name          AS held_by,
    bs.hold_expiry,
    TIMESTAMPDIFF(SECOND, NOW(), bs.hold_expiry) AS seconds_remaining
FROM Booking_Seats bs
JOIN Bookings b  ON b.booking_id  = bs.booking_id
JOIN Users    u  ON u.user_id     = b.user_id
JOIN Shows    sh ON sh.show_id    = bs.show_id
JOIN Movies   m  ON m.movie_id    = sh.movie_id
JOIN Seats    se ON se.seat_id    = bs.seat_id
WHERE bs.status      = 'held'
  AND bs.hold_expiry > NOW()
ORDER BY bs.hold_expiry;

-- Q12: Effective price breakdown per seat type for each show
SELECT
    s.show_id,
    m.title,
    s.show_time,
    s.base_price,
    fn_dynamic_price(s.show_id)                                          AS show_dynamic_price,
    ROUND(fn_dynamic_price(s.show_id) * fn_seat_type_multiplier('regular'),  2) AS regular_price,
    ROUND(fn_dynamic_price(s.show_id) * fn_seat_type_multiplier('premium'),  2) AS premium_price,
    ROUND(fn_dynamic_price(s.show_id) * fn_seat_type_multiplier('recliner'), 2) AS recliner_price
FROM Shows s
JOIN Movies m ON m.movie_id = s.movie_id
ORDER BY s.show_time;

-- ============================================================
-- SECTION 8: TRANSACTION DEMO – Concurrent Booking Handling
-- ============================================================
--
-- We wrap both attempts inside a stored procedure so that the
-- EXIT HANDLER catches the expected duplicate-key error from
-- Attempt 2 gracefully. Without a handler, MySQL Workbench
-- treats Error 1062 as a fatal script error and stops execution
-- even though the ROLLBACK is correct ACID behaviour.
-- ============================================================

DELIMITER $$

CREATE PROCEDURE sp_acid_demo()
BEGIN
    DECLARE v_show_id    INT;
    DECLARE v_booking_id INT;
    DECLARE v_seat_id    INT;
    DECLARE v_result     VARCHAR(200);

    -- ── Setup: future show so trg_prevent_past_show_booking passes ──
    INSERT INTO Shows (movie_id, screen_id, show_time, base_price)
    VALUES (1, 1, DATE_ADD(NOW(), INTERVAL 30 DAY), 200.00);
    SET v_show_id = LAST_INSERT_ID();

    -- Resolve seat_id for seat A06 on Screen 1 once (reused below)
    SELECT seat_id INTO v_seat_id
    FROM   Seats WHERE screen_id = 1 AND seat_number = 'A06';

    -- ────────────────────────────────────────────────────────────────
    -- Attempt 1: User 3 books seat A06 – should SUCCEED
    -- ────────────────────────────────────────────────────────────────
    START TRANSACTION;
        INSERT INTO Bookings (user_id, show_id, total_amount)
        VALUES (3, v_show_id, 200.00);
        SET v_booking_id = LAST_INSERT_ID();

        INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
        VALUES (v_booking_id, v_seat_id, v_show_id,
                'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR));
    COMMIT;

    SELECT 'Attempt 1 COMMITTED: seat A06 booked by user 3.' AS demo_result;

    -- ────────────────────────────────────────────────────────────────
    -- Attempt 2: User 4 tries the SAME seat – should FAIL & ROLLBACK
    -- The EXIT HANDLER catches Error 1062 (duplicate key), rolls back
    -- the transaction and logs the outcome without crashing the script.
    -- ────────────────────────────────────────────────────────────────
    BEGIN
        -- Local handler: catches any SQL error inside this inner block
        DECLARE EXIT HANDLER FOR SQLEXCEPTION
        BEGIN
            ROLLBACK;    -- undo the partial Booking insert for user 4
            SELECT 'Attempt 2 ROLLED BACK: seat A06 already taken. '
                   'UNIQUE constraint prevented double-booking. '
                   'ACID integrity confirmed.' AS demo_result;
        END;

        START TRANSACTION;
            INSERT INTO Bookings (user_id, show_id, total_amount)
            VALUES (4, v_show_id, 200.00);
            SET v_booking_id = LAST_INSERT_ID();

            -- This INSERT hits the UNIQUE KEY (show_id, seat_id) → Error 1062
            -- The EXIT HANDLER above fires, rolls back, and prints the message.
            INSERT INTO Booking_Seats (booking_id, seat_id, show_id, status, hold_expiry)
            VALUES (v_booking_id, v_seat_id, v_show_id,
                    'confirmed', DATE_ADD(NOW(), INTERVAL 1 YEAR));
        COMMIT;  -- never reached; handler exits the block first
    END;

END$$

DELIMITER ;

-- Run the ACID demo
CALL sp_acid_demo();

-- Confirm only ONE Booking_Seats row exists for seat A06 on the demo show
SELECT
    bs.booking_id,
    u.name          AS booked_by,
    se.seat_number,
    bs.status
FROM   Booking_Seats bs
JOIN   Bookings b  ON b.booking_id = bs.booking_id
JOIN   Users    u  ON u.user_id    = b.user_id
JOIN   Seats    se ON se.seat_id   = bs.seat_id
JOIN   Shows    sh ON sh.show_id   = bs.show_id
WHERE  se.seat_number = 'A06'
  AND  sh.show_time   > NOW();  -- only the demo show row

-- ============================================================
-- SECTION 9: CURSOR EXAMPLE – Iterate Bookings for a Show
-- ============================================================

DELIMITER $$

CREATE PROCEDURE sp_show_booking_details(IN p_show_id INT)
BEGIN
    DECLARE done        INT DEFAULT FALSE;
    DECLARE v_bid       INT;
    DECLARE v_user      VARCHAR(100);
    DECLARE v_amount    DECIMAL(10,2);
    DECLARE v_status    VARCHAR(20);

    DECLARE cur CURSOR FOR
        SELECT b.booking_id, u.name, b.total_amount, b.status
        FROM   Bookings b
        JOIN   Users    u ON u.user_id = b.user_id
        WHERE  b.show_id = p_show_id
        ORDER  BY b.booking_id;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = TRUE;

    CREATE TEMPORARY TABLE IF NOT EXISTS temp_booking_report (
        booking_id  INT,
        customer    VARCHAR(100),
        amount      DECIMAL(10,2),
        status      VARCHAR(20)
    );
    TRUNCATE TABLE temp_booking_report;

    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_bid, v_user, v_amount, v_status;
        IF done THEN LEAVE read_loop; END IF;
        INSERT INTO temp_booking_report VALUES (v_bid, v_user, v_amount, v_status);
    END LOOP;
    CLOSE cur;

    SELECT * FROM temp_booking_report;
    DROP TEMPORARY TABLE IF EXISTS temp_booking_report;
END$$

DELIMITER ;

-- ============================================================
-- SECTION 10: VERIFY ALL OBJECTS CREATED
-- ============================================================
SHOW TABLES;
SHOW FULL TABLES WHERE Table_type = 'VIEW';

SELECT TABLE_NAME AS `Table`, TABLE_ROWS AS `Approx Rows`
FROM   information_schema.TABLES
WHERE  TABLE_SCHEMA = 'movie_ticketing'
AND    TABLE_TYPE   = 'BASE TABLE';

-- ============================================================
-- SAMPLE PROCEDURE CALLS (run after all inserts)
-- ============================================================

-- Check seat availability for show 1 (includes held/booked/available breakdown)
CALL sp_get_available_seats(1);

-- Revenue report for Movie 1 (Kalki 2898 AD)
CALL sp_revenue_report(1);

-- Booking detail cursor for show 1
CALL sp_show_booking_details(1);

-- Dynamic price check (occupancy + peak-hour combined)
SELECT fn_dynamic_price(1) AS dynamic_price_show_1;

-- Synopsis-matching Calculate_Price function demo
SELECT
    show_id,
    title,
    base_price,
    Calculate_Price(show_id) AS calculated_price
FROM Shows
JOIN Movies USING (movie_id)
ORDER BY show_id;

-- Real-time available seats view (synopsis requirement)
SELECT * FROM Available_Seats LIMIT 20;

-- Per-seat-type price breakdown for show 3 (evening show → peak pricing applies)
SELECT
    fn_dynamic_price(3)                                          AS show_base_dynamic,
    ROUND(fn_dynamic_price(3) * fn_seat_type_multiplier('regular'),  2) AS regular_price,
    ROUND(fn_dynamic_price(3) * fn_seat_type_multiplier('premium'),  2) AS premium_price,
    ROUND(fn_dynamic_price(3) * fn_seat_type_multiplier('recliner'), 2) AS recliner_price;

-- Customer summary view
SELECT * FROM vw_customer_summary ORDER BY total_spent DESC;

-- Movie revenue view
SELECT * FROM vw_movie_revenue ORDER BY total_revenue DESC;

-- View all active holds
SELECT
    bs.booking_id,
    u.name          AS customer,
    m.title         AS movie,
    se.seat_number,
    se.seat_type,
    bs.hold_expiry,
    TIMESTAMPDIFF(SECOND, NOW(), bs.hold_expiry) AS seconds_left
FROM Booking_Seats bs
JOIN Bookings b  ON b.booking_id = bs.booking_id
JOIN Users    u  ON u.user_id    = b.user_id
JOIN Shows    sh ON sh.show_id   = bs.show_id
JOIN Movies   m  ON m.movie_id   = sh.movie_id
JOIN Seats    se ON se.seat_id   = bs.seat_id
WHERE bs.status = 'held' AND bs.hold_expiry > NOW();

-- ============================================================
-- END OF PROJECT
-- Smart Movie Ticketing and Revenue Optimization System
-- FINAL VERSION – All synopsis requirements implemented:
--   ✅ Tables (schema, 3NF)           ✅ Transactions (ACID)
--   ✅ Stored Procedures               ✅ Exception Handling (EXIT HANDLER)
--   ✅ Triggers (3 + prevent_double)   ✅ Functions (fn_dynamic_price, Calculate_Price)
--   ✅ Cursor (sp_show_booking_details) ✅ Views (4 analytical + Available_Seats)
--   ✅ Ranking / Window Functions       ✅ Peak-Demand Identification
--   ✅ Real-Time Seat Availability      ✅ Dynamic Pricing (Function + Procedure)
-- ============================================================

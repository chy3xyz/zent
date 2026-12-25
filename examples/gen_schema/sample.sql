-- Sample multi-dialect SQL DDL for `zig build run-gen-schema`

CREATE TABLE IF NOT EXISTS users (
    id BIGSERIAL PRIMARY KEY,
    email VARCHAR(120) NOT NULL UNIQUE,
    display_name VARCHAR(80) NOT NULL DEFAULT 'anonymous',
    bio TEXT,
    is_active BOOLEAN NOT NULL DEFAULT true,
    profile_json JSONB,
    embedding VECTOR(1536),
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    deleted_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS orders (
    order_id UUID PRIMARY KEY,
    user_id BIGINT NOT NULL REFERENCES users(id),
    status ENUM('pending', 'paid', 'shipped', 'cancelled') NOT NULL DEFAULT 'pending',
    total_amount NUMERIC(12, 2) NOT NULL DEFAULT '0.00',
    receipt_blob BYTEA,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX idx_orders_user_status ON orders (user_id, status);
CREATE UNIQUE INDEX idx_users_email_active ON users (email, is_active);

#include <stdint.h>
#include <mysql.h>
#include <mysqld_error.h>
#include <stdlib.h>
#include <string.h>

// These declarations match Kind, Param and Time in mysql.zig.
enum kind { NIL, INTEGER, REAL, BOOLEAN, TEXT, BLOB, DECIMAL, DATE, DATETIME, JSON };

struct param {
    const void *ptr;
    unsigned long len;
    int kind;
};

struct orm_time_value {
    unsigned int year, month, day, hour, minute, second;
    unsigned long micros;
};

int orm_mariadb_114(MYSQL *conn) {
    unsigned long version = mysql_get_server_version(conn);
    return version >= 110400 && version < 110500 && strstr(mysql_get_server_info(conn), "MariaDB");
}

// Let the installed Connector/C headers define the MYSQL_BIND layout.
int orm_execute(MYSQL_STMT *stmt, const struct param *params, size_t n,
                const char *sql, size_t len) {
    static const enum enum_field_types types[] = {
        MYSQL_TYPE_NULL, MYSQL_TYPE_LONGLONG, MYSQL_TYPE_DOUBLE,
        MYSQL_TYPE_TINY, MYSQL_TYPE_STRING, MYSQL_TYPE_BLOB,
        MYSQL_TYPE_NEWDECIMAL, MYSQL_TYPE_DATE, MYSQL_TYPE_DATETIME,
        MYSQL_TYPE_STRING
    };
    if (sql) {
        unsigned int count = (unsigned int)n;
        if (mysql_stmt_attr_set(stmt, STMT_ATTR_PREBIND_PARAMS, &count)) return 1;
    } else if (mysql_stmt_param_count(stmt) != n) return 1;
    if (!n) return mysql_stmt_execute(stmt);
    MYSQL_BIND local[16] = {0};
    MYSQL_BIND *binds = n <= 16 ? local : calloc(n, sizeof(*binds));
    MYSQL_TIME local_times[16];
    MYSQL_TIME *times = n <= 16 ? local_times : calloc(n, sizeof(*times));
    if (!binds || !times) {
        if (binds != local) free(binds);
        if (times != local_times) free(times);
        return 1;
    }
    for (size_t i = 0; i < n; i++) {
        binds[i].buffer_type = types[params[i].kind];
        if (params[i].kind == DATE || params[i].kind == DATETIME) {
            const struct orm_time_value *v = params[i].ptr;
            MYSQL_TIME *t = &times[i];
            memset(t, 0, sizeof(*t));
            t->year = v->year;
            t->month = v->month;
            t->day = v->day;
            t->hour = v->hour;
            t->minute = v->minute;
            t->second = v->second;
            t->second_part = v->micros;
            t->time_type = params[i].kind == DATE ? MYSQL_TIMESTAMP_DATE : MYSQL_TIMESTAMP_DATETIME;
            binds[i].buffer = t;
            binds[i].buffer_length = sizeof(*t);
            continue;
        }
        binds[i].buffer = (void *)params[i].ptr;
        binds[i].buffer_length = params[i].len;
        binds[i].length = &binds[i].buffer_length;
    }
    int failed = mysql_stmt_bind_param(stmt, binds) ||
        (sql ? mariadb_stmt_execute_direct(stmt, sql, len) : mysql_stmt_execute(stmt));
    if (binds != local) free(binds);
    if (times != local_times) free(times);
    return failed;
}

void orm_free_columns(MYSQL_BIND *cols, size_t n) {
    for (size_t i = 0; i < n; i++) free(cols[i].buffer);
    free(cols);
}

// Result buffers must stay at stable addresses when Zig moves the cursor.
int orm_columns(MYSQL_STMT *stmt, const int *kinds, size_t n, MYSQL_BIND **out, unsigned char *scratch, size_t capacity) {
    my_bool update = 1;
    if (mysql_stmt_attr_set(stmt, STMT_ATTR_UPDATE_MAX_LENGTH, &update) ||
        mysql_stmt_store_result(stmt)) return 1;
    MYSQL_RES *meta = mysql_stmt_result_metadata(stmt);
    if (!meta) return 1;
    MYSQL_FIELD *fields = mysql_fetch_fields(meta);
    MYSQL_BIND *cols;
    if (scratch) {
        if (n > capacity / sizeof(*cols)) {
            mysql_free_result(meta);
            return 3;
        }
        cols = (MYSQL_BIND *)scratch;
        memset(cols, 0, n * sizeof(*cols));
        scratch += n * sizeof(*cols);
        capacity -= n * sizeof(*cols);
    } else cols = calloc(n, sizeof(*cols));
    int status = 1;
    if (!cols) goto done;
    for (size_t i = 0; i < n; i++) {
        MYSQL_BIND *b = &cols[i];
        enum enum_field_types type = fields[i].type;
        status = 2;
        switch (kinds[i]) {
        case INTEGER:
            if (type != MYSQL_TYPE_TINY && type != MYSQL_TYPE_SHORT && type != MYSQL_TYPE_INT24 &&
                type != MYSQL_TYPE_LONG && type != MYSQL_TYPE_LONGLONG && type != MYSQL_TYPE_YEAR) goto done;
            b->buffer_type = MYSQL_TYPE_LONGLONG;
            b->buffer_length = sizeof(long long);
            b->is_unsigned = (fields[i].flags & UNSIGNED_FLAG) != 0;
            break;
        case REAL:
            if (type != MYSQL_TYPE_DOUBLE && type != MYSQL_TYPE_FLOAT) goto done;
            b->buffer_type = MYSQL_TYPE_DOUBLE;
            b->buffer_length = sizeof(double);
            break;
        case BOOLEAN:
            if (type != MYSQL_TYPE_TINY) goto done;
            b->buffer_type = MYSQL_TYPE_TINY;
            b->buffer_length = 1;
            break;
        case DATE:
            if (type != MYSQL_TYPE_DATE) goto done;
            b->buffer_type = MYSQL_TYPE_DATE;
            b->buffer_length = sizeof(MYSQL_TIME);
            break;
        case DATETIME:
            if (type != MYSQL_TYPE_DATETIME && type != MYSQL_TYPE_TIMESTAMP) goto done;
            b->buffer_type = MYSQL_TYPE_DATETIME;
            b->buffer_length = sizeof(MYSQL_TIME);
            break;
        case DECIMAL:
            if (type != MYSQL_TYPE_NEWDECIMAL) goto done;
            b->buffer_type = MYSQL_TYPE_STRING;
            b->buffer_length = fields[i].max_length;
            break;
        case JSON:
        case TEXT:
        case BLOB:
            // MariaDB stores JSON as LONGTEXT.
            if (type != MYSQL_TYPE_STRING && type != MYSQL_TYPE_VAR_STRING &&
                type != MYSQL_TYPE_VARCHAR && type != MYSQL_TYPE_BLOB &&
                type != MYSQL_TYPE_TINY_BLOB && type != MYSQL_TYPE_MEDIUM_BLOB &&
                type != MYSQL_TYPE_LONG_BLOB && !(kinds[i] == JSON && type == MYSQL_TYPE_JSON)) goto done;
            b->buffer_type = MYSQL_TYPE_BLOB;
            b->buffer_length = fields[i].max_length;
            break;
        default: goto done;
        }
        status = 1;
        size_t bytes = b->buffer_length ? b->buffer_length : 1;
        if (scratch) {
            size_t pad = (8 - ((uintptr_t)scratch % 8)) % 8;
            if (pad > capacity || bytes > capacity - pad) {
                status = 3;
                goto done;
            }
            b->buffer = scratch + pad;
            scratch += pad + bytes;
            capacity -= pad + bytes;
        } else b->buffer = malloc(bytes);
        if (!b->buffer) goto done;
        b->length = &b->length_value;
        b->is_null = &b->is_null_value;
        b->error = &b->error_value;
    }
    if (mysql_stmt_bind_result(stmt, cols)) goto done;
    *out = cols;
    status = 0;
done:
    mysql_free_result(meta);
    if (status && cols && !scratch) orm_free_columns(cols, n);
    return status;
}

int orm_cell(MYSQL_BIND *cols, size_t i, const void **data, unsigned long *len, int *is_unsigned) {
    MYSQL_BIND *b = &cols[i];
    if (b->is_null_value) return 0;
    if (b->error_value || b->length_value > b->buffer_length) return -1;
    *data = b->buffer;
    *len = b->length_value;
    *is_unsigned = b->is_unsigned;
    return 1;
}

void orm_time(const MYSQL_BIND *cols, size_t i, struct orm_time_value *out) {
    const MYSQL_TIME *t = cols[i].buffer;
    *out = (struct orm_time_value){ t->year, t->month, t->day, t->hour, t->minute, t->second, t->second_part };
}

int orm_in_transaction(const MYSQL *conn) {
    return (conn->server_status & SERVER_STATUS_IN_TRANS) != 0;
}

// The pool replaces failed sessions only between callbacks.
int orm_disable_reconnect(MYSQL *conn) {
    my_bool reconnect = 0;
    return mysql_options(conn, MYSQL_OPT_RECONNECT, &reconnect);
}

int orm_timeouts(MYSQL *conn, unsigned int connect_s, unsigned int io_s) {
    return mysql_options(conn, MYSQL_OPT_CONNECT_TIMEOUT, &connect_s) ||
           mysql_options(conn, MYSQL_OPT_READ_TIMEOUT, &io_s) ||
           mysql_options(conn, MYSQL_OPT_WRITE_TIMEOUT, &io_s);
}

// MySQL 8 and MariaDB 11.4 can retain both the database and utf8mb4 defaults across RESET.
// Verify actual server state in one round trip instead of trusting client caches.
int orm_reset_defaults_match(MYSQL *conn, const char *database) {
    static const char mysql_sql[] =
        "SELECT DATABASE(), @@character_set_client, @@character_set_connection,"
        " @@character_set_results, @@collation_connection, @@default_collation_for_utf8mb4";
    // Resolve the server default for SET NAMES utf8mb4 without MySQL's variable.
    static const char maria_sql[] =
        "SELECT DATABASE(), @@character_set_client, @@character_set_connection,"
        " @@character_set_results, @@collation_connection, COLLATION(_utf8mb4'')";
    unsigned long version = mysql_get_server_version(conn);
    if (strcmp(mysql_character_set_name(conn), "utf8mb4") != 0) return 0;
    const char *sql;
    if (orm_mariadb_114(conn))
        sql = maria_sql;
    else if (version >= 80011 && version < 90000)
        sql = mysql_sql;
    else
        return 0;
    if (mysql_real_query(conn, sql, strlen(sql)))
        return mysql_errno(conn) == ER_UNKNOWN_SYSTEM_VARIABLE ? 0 : -1;
    MYSQL_RES *res = mysql_store_result(conn);
    if (!res) return -1;
    MYSQL_ROW row = mysql_fetch_row(res);
    if (!row || mysql_num_fields(res) != 6 || mysql_num_rows(res) != 1) {
        mysql_free_result(res);
        return -1;
    }
    int match = row[0] &&
        strcmp(row[0], database) == 0 &&
        row[1] && strcmp(row[1], "utf8mb4") == 0 &&
        row[2] && strcmp(row[2], "utf8mb4") == 0 &&
        row[3] && strcmp(row[3], "utf8mb4") == 0 &&
        row[4] && row[5] && strcmp(row[4], row[5]) == 0;
    mysql_free_result(res);
    return match;
}

int orm_tls(MYSQL *conn, const char *ca) {
    my_bool yes = 1;
    return mysql_options(conn, MYSQL_OPT_SSL_CA, ca) ||
           mysql_options(conn, MYSQL_OPT_SSL_ENFORCE, &yes) ||
           mysql_options(conn, MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &yes);
}

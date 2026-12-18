#include <mysql.h>
#include <stdlib.h>

struct param {
    const void *ptr;
    unsigned long len;
    int kind;
};

// Let the installed Connector/C headers define the MYSQL_BIND layout.
int orm_execute(MYSQL_STMT *stmt, const struct param *params, size_t n) {
    static const enum enum_field_types types[] = {
        MYSQL_TYPE_NULL, MYSQL_TYPE_LONGLONG, MYSQL_TYPE_DOUBLE,
        MYSQL_TYPE_TINY, MYSQL_TYPE_STRING, MYSQL_TYPE_LONG
    };
    if (mysql_stmt_param_count(stmt) != n) return 1;
    if (!n) return mysql_stmt_execute(stmt);
    MYSQL_BIND *binds = calloc(n, sizeof(*binds));
    if (!binds) return 1;
    for (size_t i = 0; i < n; i++) {
        binds[i].buffer_type = types[params[i].kind];
        binds[i].is_unsigned = types[params[i].kind] == MYSQL_TYPE_LONG;
        binds[i].buffer = (void *)params[i].ptr;
        binds[i].buffer_length = params[i].len;
        binds[i].length = &binds[i].buffer_length;
    }
    int failed = mysql_stmt_bind_param(stmt, binds) || mysql_stmt_execute(stmt);
    free(binds);
    return failed;
}

void orm_free_columns(MYSQL_BIND *cols, size_t n) {
    for (size_t i = 0; i < n; i++) free(cols[i].buffer);
    free(cols);
}

// Result buffers must stay at stable addresses when Zig moves the cursor.
int orm_columns(MYSQL_STMT *stmt, const int *kinds, size_t n, MYSQL_BIND **out) {
    my_bool update = 1;
    if (mysql_stmt_attr_set(stmt, STMT_ATTR_UPDATE_MAX_LENGTH, &update) ||
        mysql_stmt_store_result(stmt)) return 1;
    MYSQL_RES *meta = mysql_stmt_result_metadata(stmt);
    if (!meta) return 1;
    MYSQL_FIELD *fields = mysql_fetch_fields(meta);
    MYSQL_BIND *cols = calloc(n, sizeof(*cols));
    int status = 1;
    if (!cols) goto done;
    for (size_t i = 0; i < n; i++) {
        MYSQL_BIND *b = &cols[i];
        enum enum_field_types type = fields[i].type;
        status = 2;
        switch (kinds[i]) {
        case 1:
            if (type != MYSQL_TYPE_LONGLONG) goto done;
            b->buffer_type = MYSQL_TYPE_LONGLONG;
            b->buffer_length = sizeof(long long);
            break;
        case 2:
            if (type != MYSQL_TYPE_DOUBLE) goto done;
            b->buffer_type = MYSQL_TYPE_DOUBLE;
            b->buffer_length = sizeof(double);
            break;
        case 3:
            if (type != MYSQL_TYPE_TINY) goto done;
            b->buffer_type = MYSQL_TYPE_TINY;
            b->buffer_length = 1;
            break;
        case 4:
            if (type != MYSQL_TYPE_STRING && type != MYSQL_TYPE_VAR_STRING &&
                type != MYSQL_TYPE_VARCHAR && type != MYSQL_TYPE_BLOB &&
                type != MYSQL_TYPE_TINY_BLOB && type != MYSQL_TYPE_MEDIUM_BLOB &&
                type != MYSQL_TYPE_LONG_BLOB) goto done;
            b->buffer_type = MYSQL_TYPE_BLOB;
            b->buffer_length = fields[i].max_length;
            break;
        default: goto done;
        }
        status = 1;
        b->buffer = malloc(b->buffer_length ? b->buffer_length : 1);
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
    if (status && cols) orm_free_columns(cols, n);
    return status;
}

int orm_cell(MYSQL_BIND *cols, size_t i, const void **data, unsigned long *len) {
    MYSQL_BIND *b = &cols[i];
    if (b->is_null_value) return 0;
    if (b->error_value || b->length_value > b->buffer_length) return -1;
    *data = b->buffer;
    *len = b->length_value;
    return 1;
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

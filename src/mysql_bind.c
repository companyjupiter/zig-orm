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
        MYSQL_TYPE_TINY, MYSQL_TYPE_STRING
    };
    if (mysql_stmt_param_count(stmt) != n) return 1;
    if (!n) return mysql_stmt_execute(stmt);
    MYSQL_BIND *binds = calloc(n, sizeof(*binds));
    if (!binds) return 1;
    for (size_t i = 0; i < n; i++) {
        binds[i].buffer_type = types[params[i].kind];
        binds[i].buffer = (void *)params[i].ptr;
        binds[i].buffer_length = params[i].len;
        binds[i].length = &binds[i].buffer_length;
    }
    int failed = mysql_stmt_bind_param(stmt, binds) || mysql_stmt_execute(stmt);
    free(binds);
    return failed;
}

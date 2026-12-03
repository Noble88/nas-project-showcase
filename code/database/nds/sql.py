"""Real PostgreSQL parser boundaries; transaction contract is deliberately explicit."""


class InputValidationError(ValueError):
    """An explicitly identified caller input error, positively before effects."""

# A server-enforced explicit transaction block prevents COMMIT inside called
# functions. Procedures/DO, SQL EXECUTE, EXPLAIN utilities and session-control
# constructs are excluded in this mode. Native mode retains ordinary role SQL.
TRANSACTIONAL_NODES = frozenset({
    'SelectStmt', 'InsertStmt', 'UpdateStmt', 'DeleteStmt', 'MergeStmt',
    'CreateStmt', 'CreateTableAsStmt', 'ViewStmt', 'IndexStmt', 'AlterTableStmt',
    'CreateSeqStmt', 'AlterSeqStmt', 'DropStmt', 'TruncateStmt', 'CommentStmt',
    'GrantStmt', 'GrantRoleStmt', 'CreateSchemaStmt', 'CreateFunctionStmt',
    'CreateTrigStmt', 'RuleStmt', 'CreateEnumStmt', 'AlterEnumStmt',
})


def plan(sql, mode):
    from pglast import parse_sql, split
    from pglast.parser import ParseError
    if mode not in ('transactional', 'native'):
        raise InputValidationError('Unknown SQL execution mode')
    if not isinstance(sql, str) or not sql.strip():
        raise InputValidationError('SQL must be nonempty text')
    try:
        trees = parse_sql(sql)
        statements = list(split(sql, with_parser=True))
    except ParseError as error:
        raise InputValidationError(str(error)) from error
    if len(trees) != len(statements):
        raise RuntimeError('Parser boundary disagreement')
    for raw in trees:
        node = raw.stmt
        name = type(node).__name__
        if mode == 'transactional' and name not in TRANSACTIONAL_NODES:
            raise InputValidationError(name + ' is unsupported in transactional mode; choose explicit native mode')
        if name == 'CopyStmt' and node.is_from and node.filename is None:
            raise InputValidationError('COPY FROM STDIN requires a separate input-stream contract')
    return statements

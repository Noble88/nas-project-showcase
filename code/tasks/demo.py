"""New fictional walkthrough of the actual task schema; memory only."""
from pathlib import Path
import sqlite3

db = sqlite3.connect(':memory:')
db.executescript(Path(__file__).with_name('schema.sql').read_text(encoding='utf-8-sig'))
db.execute('INSERT INTO tasks(id, goal, area, environment_path) VALUES (?,?,?,?)',
           ('DEMO-1', 'Explain a queue invariant', 'Example', 'Tasks/Example/DEMO-1'))
assert db.execute('SELECT status FROM tasks WHERE id=?', ('DEMO-1',)).fetchone()[0] == 'active'
print('Unfinished:', db.execute('SELECT id,goal,status FROM unfinished_tasks').fetchall())
db.execute('UPDATE tasks SET status=? WHERE id=?', ('complete', 'DEMO-1'))
assert db.execute('SELECT count(*) FROM unfinished_tasks').fetchone()[0] == 0
try:
    db.execute('UPDATE tasks SET redacted=1 WHERE id=?', ('DEMO-1',))
except sqlite3.IntegrityError:
    print('Redaction invariant: retained personal fields cannot remain in a redacted row.')
else:
    raise AssertionError('Expected redaction constraint')
db.close()
print('Fictional task walkthrough passed; no file database was opened.')

"""Candidate-window transition contract shared by search fields (query, preview and commit must stay with one owner)."""
import hashlib


def text_hash(text):
    return str(int.from_bytes(hashlib.sha256(text.encode()).digest()[:8], 'little'))


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def validate_candidate_transitions(artifact, report):
    """Search commits are allowed only when bound to the original typed syllable and owner.

    Images/WindowServer authority are checked by Zig and the separate Swift pixel oracle.
    This check independently binds their accepted manifest to the live input report.
    """
    require(set(artifact) == {'schema', 'source_id', 'rows', 'search_transitions'}, 'candidate artifact fields')
    require(artifact['schema'] == 'maru.session-dock-ime-candidate-observation.v1', 'search candidate schema')
    require(artifact['source_id'] == 'com.apple.inputmethod.Korean.2SetKorean', 'candidate source')
    rows, transitions = artifact['rows'], artifact['search_transitions']
    require(len(rows) == len(transitions) == 5, 'five candidate transitions required')
    ids = [r['window_id'] for r in rows]
    require(len(set(ids)) == 5 and all(i > 0 for i in ids), 'candidate window identity replay')
    expected = {'query_bytes': 3, 'query_hash': int(text_hash('한')),
                'preedit_bytes': 0, 'preedit_hash': int(text_hash(''))}
    preview = {'query_bytes': 3, 'query_hash': int(text_hash('한')),
               'preedit_bytes': 3, 'preedit_hash': int(text_hash('韓'))}
    for index, (row, transition) in enumerate(zip(rows, transitions)):
        witness = report['observations'][index + 2]
        states = [transition[k] for k in ('before', 'opened', 'closed')]
        counts = [transition[k + '_counters'] for k in ('before', 'opened', 'closed')]
        before = states[0]
        require(before['owner_generation'] > 0 and before['owner_generation'] == witness['owner_generation'], 'candidate owner/report binding')
        for key in ('query_bytes', 'query_hash', 'preedit_bytes', 'preedit_hash'):
            require(before[key] == int(witness[key]), 'candidate query/report binding')
        require(counts[0]['pty_input_bytes'] == witness['terminal_bytes'] and row['counters'] == counts[0], 'candidate counter/report binding')
        for state in states:
            require(state['owner_generation'] == before['owner_generation'] and
                    state['first_responder'] is True and state['search_owner'] is True, 'candidate lost search owner')
        for interval, (a, b, ca, cb) in enumerate(zip(states, states[1:], counts, counts[1:])):
            require(ca['pty_input_bytes'] == cb['pty_input_bytes'] and
                    ca['base_screen_generation'] == cb['base_screen_generation'], 'candidate changed terminal')
            delta = cb['committed_text_callbacks'] - ca['committed_text_callbacks']
            if interval == 1 and all(a[k] == value for k, value in preview.items()):
                require(delta == 1 and all(b[k] == value for k, value in expected.items()), 'candidate preview did not cancel to original')
            require((delta == 0 and a == b) or
                    (delta == 1 and (all(b[k] == value for k, value in expected.items()) or
                                     (interval == 0 and all(b[k] == value for k, value in preview.items())))), 'candidate commit transition')

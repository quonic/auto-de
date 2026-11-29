// Atom cache: name <-> atom maps (seeded with the predefined atoms) and an
// asynchronous batch intern that calls back once every name is resolved.
package x11

import "core:strings"

Atom_Cache :: struct {
	by_name: map[string]Atom,
	by_atom: map[Atom]string, // owns the names of non-predefined atoms
}

atom_cache_init :: proc(cache: ^Atom_Cache) {
	for name, i in PREDEFINED_ATOM_NAMES {
		if i > 0 {
			cache.by_name[name] = Atom(i)
			cache.by_atom[Atom(i)] = name
		}
	}
}

atom_cache_destroy :: proc(cache: ^Atom_Cache) {
	for atom, name in cache.by_atom {
		if atom > LAST_PREDEFINED_ATOM {
			delete(name)
		}
	}
	delete(cache.by_name)
	delete(cache.by_atom)
}

// Record an atom (the name is cloned).
atom_cache_add :: proc(cache: ^Atom_Cache, name: string, atom: Atom) {
	if atom == NONE || atom in cache.by_atom {
		return
	}
	owned := strings.clone(name)
	cache.by_atom[atom] = owned
	cache.by_name[owned] = atom
}

atom_lookup :: proc(conn: ^Connection, name: string) -> (Atom, bool) {
	a, ok := conn.atoms.by_name[name]
	return a, ok
}

atom_name :: proc(conn: ^Connection, atom: Atom) -> (string, bool) {
	n, ok := conn.atoms.by_atom[atom]
	return n, ok
}

// `atoms[i]` is the atom of names[i]; only valid during the callback. `err`
// is the first error (atoms that failed are NONE).
Intern_Atoms_Callback :: #type proc(conn: ^Connection, atoms: []Atom, err: ^Error, data: rawptr)

@(private)
Atom_Batch :: struct {
	names:     []string,
	atoms:     []Atom,
	remaining: int,
	err:       Error,
	failed:    bool,
	cb:        Intern_Atoms_Callback,
	data:      rawptr,
}

@(private)
Atom_Batch_Item :: struct {
	batch: ^Atom_Batch,
	index: int,
}

// Intern all `names` (one InternAtom each, pipelined) and add them to the
// cache. Names already cached are not sent. If all are cached, `cb` runs
// before this returns.
intern_atoms :: proc(conn: ^Connection, names: []string, cb: Intern_Atoms_Callback, data: rawptr = nil) {
	batch := new(Atom_Batch)
	batch.names = make([]string, len(names))
	batch.atoms = make([]Atom, len(names))
	batch.cb = cb
	batch.data = data
	batch.remaining = 1 // held until every request is queued
	for name, i in names {
		batch.names[i] = strings.clone(name)
		if a, ok := conn.atoms.by_name[name]; ok {
			batch.atoms[i] = a
			continue
		}
		item := new(Atom_Batch_Item)
		item^ = Atom_Batch_Item{batch = batch, index = i}
		batch.remaining += 1
		if intern_atom(conn, name, false, atom_batch_reply, item) == 0 {
			free(item)
			batch.remaining -= 1
		}
	}
	atom_batch_step(conn, batch)
}

@(private)
atom_batch_reply :: proc(conn: ^Connection, atom: Atom, err: ^Error, data: rawptr) {
	item := (^Atom_Batch_Item)(data)
	batch, index := item.batch, item.index
	free(item)
	if err != nil {
		if !batch.failed {
			batch.failed = true
			batch.err = err^
		}
	} else {
		batch.atoms[index] = atom
		atom_cache_add(&conn.atoms, batch.names[index], atom)
	}
	atom_batch_step(conn, batch)
}

@(private)
atom_batch_step :: proc(conn: ^Connection, batch: ^Atom_Batch) {
	batch.remaining -= 1
	if batch.remaining > 0 {
		return
	}
	if batch.cb != nil {
		batch.cb(conn, batch.atoms, batch.failed ? &batch.err : nil, batch.data)
	}
	for n in batch.names {
		delete(n)
	}
	delete(batch.names)
	delete(batch.atoms)
	free(batch)
}

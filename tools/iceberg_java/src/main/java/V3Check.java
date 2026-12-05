import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Set;
import java.util.List;
import java.util.Map;
import java.util.UUID;

import org.apache.iceberg.DataFile;
import org.apache.iceberg.DeleteFile;
import org.apache.iceberg.FileFormat;
import org.apache.iceberg.FileScanTask;
import org.apache.iceberg.PartitionSpec;
import org.apache.iceberg.Schema;
import org.apache.iceberg.Snapshot;
import org.apache.iceberg.Table;
import org.apache.iceberg.TableMetadata;
import org.apache.iceberg.HasTableOperations;
import org.apache.iceberg.KeyedSnapshots;
import org.apache.iceberg.EngineEncryptedTables;
import org.apache.iceberg.ManifestFile;
import org.apache.iceberg.MetadataColumns;
import org.apache.iceberg.data.parquet.GenericParquetReaders;
import org.apache.iceberg.encryption.EncryptedOutputFile;
import org.apache.iceberg.encryption.EncryptingFileIO;
import org.apache.iceberg.io.InputFile;
import org.apache.iceberg.TableOperations;
import org.apache.iceberg.encryption.BaseEncryptedKey;
import java.nio.ByteBuffer;
import org.apache.iceberg.PartitionKey;
import org.apache.iceberg.SnapshotRef;
import org.apache.iceberg.catalog.Namespace;
import org.apache.iceberg.catalog.TableIdentifier;
import org.apache.iceberg.data.GenericRecord;
import org.apache.iceberg.data.IcebergGenerics;
import org.apache.iceberg.data.Record;
import org.apache.iceberg.data.parquet.GenericParquetWriter;
import org.apache.iceberg.deletes.BaseDVFileWriter;
import org.apache.iceberg.deletes.PositionDelete;
import org.apache.iceberg.deletes.PositionDeleteWriter;
import org.apache.iceberg.io.CloseableIterable;
import org.apache.iceberg.io.DataWriter;
import org.apache.iceberg.io.DeleteWriteResult;
import org.apache.iceberg.io.OutputFile;
import org.apache.iceberg.io.OutputFileFactory;
import org.apache.iceberg.parquet.Parquet;
import org.apache.iceberg.rest.RESTCatalog;
import org.apache.iceberg.types.Types;

/**
 * Iceberg Java's v3 table against `cosmostore serve` (ADR-0122 slice 6).
 *
 * <p>{@code create}: a v3 table made by the REST catalog (its compaction then disabled by the check, so that its
 * files stay as written until it is enabled).
 *
 * <p>{@code write}: three files appended, and a deletion vector of the first
 * file's positions 0 and 1 written by Iceberg's own {@code BaseDVFileWriter} and committed as a row delta. It prints
 * each live row as {@code row <id> <row id>}: a file's first row id plus the row's position.
 *
 * <p>{@code read}: the table read back by Iceberg's generic reader; prints {@code id <id>} per row, the table's
 * format version, next row id, and the current snapshot's operation and first row id.
 *
 * <p>{@code dvmerge-create}, {@code dvmerge-write}, {@code dvmerge-read} (ADR-0165 §4): a v2 table of two
 * partitions, its position deletes written by Java's position writer, upgraded to v3, and a deletion vector added for
 * a file that already has a position delete file, so that compaction here merges the two into one vector.
 *
 * <p>{@code branches} (ADR-0165 §3): a v3 table appended to on {@code main} and on a branch in turns; each data file's
 * first row id and rows printed by ref, so that the check sees that no two files' ids overlap.
 *
 * <p>{@code engenc-create}, {@code engenc-write}, {@code engenc-read} (ADR-0169): a v3 table its engine encrypts as
 * Iceberg 1.10 does ({@code EngineEncryptedTables}): three files appended, each Parquet AES_GCM_V1 under a 16-byte key
 * of its own, its manifests AES-GCM streams. It prints each row's id and row id, each live file's first row id, rows
 * and whether it has a key, and whether every manifest has one.
 *
 * <p>{@code engdel-create}, then for {@code engdel2}, {@code engdel3} and {@code engdv} {@code -write} and {@code -read}
 * (ADR-0171): tables its engine encrypts, with deletes Java's engine writes: {@code engdel2} (v2) two position delete
 * files and an equality delete file, {@code engdel3} (v3) an equality delete file, {@code engdv} (v3) a deletion
 * vector. Each prints its live files and delete files, whether each has a key, and its rows read as Spark reads them
 * (each delete file opened with its key), with their row ids in v3; or that Java does not read them.
 *
 * <p>usage: java V3Check ENDPOINT WAREHOUSE_ARN create|upgrade|ctas|rtas|calls|write|dvmerge-*|branches|read (AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set)
 */
public class V3Check {
    static final Schema SCHEMA = new Schema(
        Types.NestedField.required(1, "id", Types.LongType.get()),
        Types.NestedField.optional(2, "data", Types.StringType.get()));

    static RESTCatalog catalog(String endpoint, String warehouse) {
        Map<String, String> p = new HashMap<>();
        p.put("uri", endpoint + "/iceberg");
        p.put("warehouse", warehouse);
        p.put("rest.sigv4-enabled", "true");
        p.put("rest.signing-name", "s3tables");
        p.put("rest.signing-region", "us-east-1");
        p.put("io-impl", "org.apache.iceberg.aws.s3.S3FileIO");
        p.put("s3.endpoint", endpoint);
        p.put("s3.path-style-access", "true");
        p.put("client.region", "us-east-1");
        p.put("s3.access-key-id", System.getenv("AWS_ACCESS_KEY_ID"));
        p.put("s3.secret-access-key", System.getenv("AWS_SECRET_ACCESS_KEY"));
        p.put("rest.access-key-id", System.getenv("AWS_ACCESS_KEY_ID"));
        p.put("rest.secret-access-key", System.getenv("AWS_SECRET_ACCESS_KEY"));
        RESTCatalog c = new RESTCatalog();
        c.initialize("cosmo", p);
        return c;
    }

    interface Call { void run() throws Exception; }

    static void call(String name, Call c) {
        try {
            c.run();
            System.out.println("call-" + name + " ok");
        } catch (Throwable e) {
            if (System.getenv("CALL_TRACES") != null) e.printStackTrace();
            System.out.println("call-" + name + " " + e.getClass().getSimpleName() + ":" + String.valueOf(e.getMessage()).replace(' ', '_'));
        }
    }

    static long count(Table table) throws Exception {
        long n = 0;
        try (CloseableIterable<Record> rows = IcebergGenerics.read(table).build()) {
            for (Record r : rows) n++;
        }
        return n;
    }

    static int countSnapshots(Table table) {
        int n = 0;
        for (Snapshot s : table.snapshots()) n++;
        return n;
    }

    /** A file of `rows` rows of `table`'s schema (its columns past the first two null). */
    static DataFile writeFileIn(Table table, long first, int rows) throws Exception {
        OutputFile out = table.io().newOutputFile(table.locationProvider().newDataLocation(UUID.randomUUID() + ".parquet"));
        DataWriter<Record> w = Parquet.writeData(out)
            .schema(table.schema())
            .createWriterFunc(GenericParquetWriter::create)
            .overwrite()
            .withSpec(table.spec())
            .build();
        try (w) {
            for (int i = 0; i < rows; i++) {
                GenericRecord r = GenericRecord.create(table.schema());
                r.setField("id", first + i);
                r.setField("data", "row " + (first + i));
                w.write(r);
            }
        }
        return w.toDataFile();
    }

    static DataFile writeFile(Table table, long first, int rows) throws Exception {
        OutputFile out = table.io().newOutputFile(table.locationProvider().newDataLocation(UUID.randomUUID() + ".parquet"));
        DataWriter<Record> w = Parquet.writeData(out)
            .schema(SCHEMA)
            .createWriterFunc(GenericParquetWriter::create)
            .overwrite()
            .withSpec(PartitionSpec.unpartitioned())
            .build();
        try (w) {
            for (int i = 0; i < rows; i++) {
                GenericRecord r = GenericRecord.create(SCHEMA);
                r.setField("id", first + i);
                r.setField("data", "row " + (first + i));
                w.write(r);
            }
        }
        return w.toDataFile();
    }

    static final Schema PARTED = new Schema(
        Types.NestedField.required(1, "id", Types.LongType.get()),
        Types.NestedField.optional(2, "data", Types.StringType.get()),
        Types.NestedField.required(3, "part", Types.IntegerType.get()));

    /**
     * A file of `rows` rows of PARTED, all of partition `part`, in `table`'s spec (identity of `part`); each row's
     * `data` of `pad` random hex characters, so that a file can be made too large for compaction to take.
     */
    static DataFile writeParted(Table table, long first, int rows, int part, int pad) throws Exception {
        java.security.SecureRandom random = new java.security.SecureRandom();
        OutputFile out = table.io().newOutputFile(table.locationProvider().newDataLocation(UUID.randomUUID() + ".parquet"));
        PartitionKey key = new PartitionKey(table.spec(), table.schema());
        GenericRecord probe = GenericRecord.create(table.schema());
        probe.setField("id", first);
        probe.setField("part", part);
        key.partition(probe);
        DataWriter<Record> w = Parquet.writeData(out)
            .schema(table.schema())
            .createWriterFunc(GenericParquetWriter::create)
            .overwrite()
            .withSpec(table.spec())
            .withPartition(key)
            .build();
        try (w) {
            for (int i = 0; i < rows; i++) {
                GenericRecord r = GenericRecord.create(table.schema());
                r.setField("id", first + i);
                StringBuilder data = new StringBuilder("row " + (first + i));
                byte[] noise = new byte[pad / 2];
                random.nextBytes(noise);
                for (byte x : noise) data.append(String.format("%02x", x & 0xFF));
                r.setField("data", data.toString());
                r.setField("part", part);
                w.write(r);
            }
        }
        return w.toDataFile();
    }

    /** Position deletes of `positions` in `file`, by Java's position writer, in `file`'s partition. */
    static DeleteFile positionDeletes(Table table, DataFile file, long... positions) throws Exception {
        OutputFile out = table.io().newOutputFile(
            table.locationProvider().newDataLocation(UUID.randomUUID() + "-deletes.parquet"));
        PositionDeleteWriter<Record> w = Parquet.writeDeletes(out).withSpec(table.spec()).withPartition(file.partition())
            .overwrite().buildPositionWriter();
        try (w) {
            PositionDelete<Record> pd = PositionDelete.create();
            for (long p : positions) w.write(pd.set(file.location(), p, null));
        }
        return w.toDeleteFile();
    }

    /** Each live row's id, then the table and how its scan plans its files' deletes. */
    static void printDeletes(Table table) throws Exception {
        try (CloseableIterable<Record> rows = IcebergGenerics.read(table).build()) {
            for (Record r : rows) System.out.println("id " + r.getField("id"));
        }
        int most = 0;
        int vectors = 0;
        int parquet = 0;
        for (FileScanTask t : table.newScan().planFiles()) {
            most = Math.max(most, t.deletes().size());
            for (DeleteFile d : t.deletes()) {
                if (d.format() == FileFormat.PUFFIN) vectors++; else parquet++;
            }
        }
        System.out.println("most-deletes-a-file " + most);
        System.out.println("vectors " + vectors);
        System.out.println("parquet-deletes " + parquet);
        String added = table.currentSnapshot().summary().get("added-dvs");
        System.out.println("added-dvs " + (added == null ? "none" : added));
        print(table);
    }

    /** A file of `rows` rows written as `table`'s engine encrypts it: Parquet AES_GCM_V1 under a key of its own. */
    static DataFile writeEncrypted(Table table, long first, int rows) throws Exception {
        OutputFile plain = table.io().newOutputFile(
            table.locationProvider().newDataLocation(UUID.randomUUID() + ".parquet"));
        EncryptedOutputFile out = EngineEncryptedTables.encryption(table).encrypt(plain);
        // Its key in its entry: `writeData` encrypts with it but does not keep it, as Iceberg's own writer factories
        // add it themselves.
        DataWriter<Record> w = Parquet.writeData(out)
            .schema(SCHEMA)
            .createWriterFunc(GenericParquetWriter::create)
            .overwrite()
            .withSpec(PartitionSpec.unpartitioned())
            .withKeyMetadata(out.keyMetadata())
            .build();
        try (w) {
            for (int i = 0; i < rows; i++) {
                GenericRecord r = GenericRecord.create(SCHEMA);
                r.setField("id", first + i);
                r.setField("data", "row " + (first + i));
                w.write(r);
            }
        }
        return w.toDataFile();
    }

    /**
     * An encrypted table's live files: `file <first row id> <rows> <keyed>` each; with `rowIds`, `row <id> <row id>`
     * for each row its file holds a `_row_id` for (a merged file's); whether every manifest has a key, and its rows by Java's reader.
     */
    static void printEncrypted(Table table, boolean rowIds) throws Exception {
        Schema projection = new Schema(SCHEMA.findField("id"), MetadataColumns.ROW_ID);
        int files = 0;
        int mostGroups = 0;
        for (FileScanTask t : table.newScan().planFiles()) {
            files++;
            DataFile f = t.file();
            System.out.println("file " + f.firstRowId() + " " + f.recordCount() + " " + (f.keyMetadata() != null));
            InputFile in = ((EncryptingFileIO) table.io()).newInputFile(f);
            mostGroups = Math.max(mostGroups, org.apache.iceberg.parquet.RowGroupCount.of(in));
            System.out.println("key-length " + ((org.apache.iceberg.encryption.NativeEncryptionInputFile) in)
                .keyMetadata().encryptionKey().remaining());
            // The file's first row id as the reader's constant: it reads a row's stored `_row_id`, and one with none
            // as the first row id plus its position (a merged file's are stored; were they not, the merged file's new
            // first row id would show).
            Map<Integer, Object> constants = new HashMap<>();
            constants.put(MetadataColumns.ROW_ID.fieldId(), f.firstRowId());
            try (CloseableIterable<Record> rs = Parquet.read(in).project(projection)
                    .createReaderFunc(fs -> GenericParquetReaders.buildReader(projection, fs, constants)).build()) {
                for (Record r : rs) {
                    if (rowIds && r.getField("_row_id") != null) System.out.println("row " + r.getField("id") + " " + r.getField("_row_id"));
                }
            }
        }
        System.out.println("files " + files);
        System.out.println("most-row-groups " + mostGroups);
        boolean keyed = true;
        int manifests = 0;
        for (ManifestFile m : table.currentSnapshot().allManifests(table.io())) {
            manifests++;
            if (m.keyMetadata() == null) keyed = false;
        }
        System.out.println("manifests-keyed " + (manifests > 0 && keyed));
        try (CloseableIterable<Record> rows = IcebergGenerics.read(table).build()) {
            for (Record r : rows) System.out.println("id " + r.getField("id"));
        }
        print(table);
    }

    /**
     * A table with deletes its engine encrypts (ADR-0171): `files`, `delete-files`, whether every delete file and
     * manifest has a key, and each row read as Spark reads it (`id`, and `row <id> <row id>` with `rowIds`); or
     * `read-fails <exception>`.
     */
    static void printDeletes(Table table, boolean rowIds) {
        int files = 0;
        Set<String> deletes = new HashSet<>();
        boolean deletesKeyed = true;
        for (FileScanTask t : table.newScan().planFiles()) {
            files++;
            for (DeleteFile d : t.deletes()) {
                if (deletes.add(d.location()) && d.keyMetadata() == null) deletesKeyed = false;
            }
        }
        System.out.println("files " + files);
        System.out.println("delete-files " + deletes.size());
        // Only of delete files there are (the M53 exit review's N1): `none` when the table has none left.
        System.out.println("deletes-keyed " + (deletes.isEmpty() ? "none" : Boolean.toString(deletesKeyed)));
        boolean keyed = true;
        int manifests = 0;
        for (ManifestFile m : table.currentSnapshot().allManifests(table.io())) {
            manifests++;
            if (m.keyMetadata() == null) keyed = false;
        }
        System.out.println("manifests-keyed " + (manifests > 0 && keyed));
        try {
            for (long[] r : org.apache.iceberg.data.EncryptedDeletes.rows(table, rowIds)) {
                System.out.println("id " + r[0]);
                if (rowIds) System.out.println("row " + r[0] + " " + r[1]);
            }
        } catch (Exception e) {
            System.out.println("read-fails " + e.getClass().getSimpleName());
        }
        print(table);
    }

    /** `engenc` (16-byte keys) or `engenc32` (32-byte keys), as their engine sees them. */
    static Table encryptedTable(RESTCatalog c, boolean engenc) {
        String name = engenc ? "engenc" : "engenc32";
        return EngineEncryptedTables.of(c.loadTable(TableIdentifier.of(Namespace.of("javans"), name)), engenc ? 16 : 32);
    }

    public static void main(String[] args) throws Exception {
        RESTCatalog c = catalog(args[0], args[1]);
        TableIdentifier name = TableIdentifier.of(Namespace.of("javans"), "v3");
        if (args[2].equals("create")) {
            c.createNamespace(Namespace.of("javans"));
            Table table = c.buildTable(name, SCHEMA)
                .withPartitionSpec(PartitionSpec.unpartitioned())
                .withProperty("format-version", "3")
                .create();
            System.out.println("format " + ((HasTableOperations) table).operations().current().formatVersion());
        } else if (args[2].equals("upgrade")) {
            // A v2 table upgraded to v3 by its `format-version` property, as Iceberg Java sends it.
            TableIdentifier v2 = TableIdentifier.of(Namespace.of("javans"), "upgraded");
            Table table = c.buildTable(v2, SCHEMA).withProperty("format-version", "2").create();
            System.out.println("before " + ((HasTableOperations) table).operations().current().formatVersion());
            table.updateProperties().set("format-version", "3").commit();
            table.refresh();
            TableMetadata m = ((HasTableOperations) table).operations().current();
            System.out.println("format " + m.formatVersion());
            System.out.println("next-row-id " + m.nextRowId());
            table.newAppend().appendFile(writeFile(table, 0, 5)).commit();
            table.refresh();
            System.out.println("first-row-id " + table.currentSnapshot().firstRowId());
            System.out.println("after-append " + ((HasTableOperations) table).operations().current().nextRowId());
        } else if (args[2].equals("views")) {
            // Views and nested namespaces (ADR-0134), with Iceberg Java's view builder.
            TableIdentifier v = TableIdentifier.of(Namespace.of("javans"), "jview");
            c.buildView(v).withSchema(SCHEMA).withDefaultNamespace(Namespace.of("javans"))
                .withQuery("spark", "select id from javans.v3").withProperty("comment", "one").create();
            var view = c.loadView(v);
            System.out.println("view-sql " + view.sqlFor("spark").sql().replace(' ', '_'));
            c.buildView(v).withSchema(SCHEMA).withDefaultNamespace(Namespace.of("javans"))
                .withQuery("spark", "select id from javans.v3 where id > 1").replace();
            view = c.loadView(v);
            System.out.println("view-versions " + view.history().size());
            System.out.println("view-current " + view.currentVersion().versionId());
            // As Java's builder keeps them (ADR-0136 §2): one schema, and versions past the history size expired.
            System.out.println("view-schemas " + view.schemas().size());
            view.updateProperties().set("version.history.num-entries", "2").commit();
            for (int i = 2; i <= 3; i++) {
                c.buildView(v).withSchema(SCHEMA).withDefaultNamespace(Namespace.of("javans"))
                    .withQuery("spark", "select id from javans.v3 where id > " + i).replace();
            }
            view = c.loadView(v);
            int kept = 0;
            for (var ignored : view.versions()) { kept++; }
            System.out.println("view-kept " + kept + "_" + view.currentVersion().versionId());
            System.out.println("views-listed " + c.listViews(Namespace.of("javans")).size());
            TableIdentifier moved = TableIdentifier.of(Namespace.of("javans"), "jview2");
            c.renameView(v, moved);
            System.out.println("view-renamed " + (c.viewExists(moved) && !c.viewExists(v)));
            System.out.println("view-dropped " + c.dropView(moved));
            Namespace nested = Namespace.of("jdeep", "er");
            c.createNamespace(Namespace.of("jdeep"));
            c.createNamespace(nested);
            TableIdentifier nt = TableIdentifier.of(nested, "t");
            Table table = c.createTable(nt, SCHEMA, PartitionSpec.unpartitioned(), Map.of("format-version", "2"));
            table.newAppend().appendFile(writeFileIn(table, 0, 3)).commit();
            System.out.println("nested-rows " + count(c.loadTable(nt)));
            System.out.println("nested-listed " + c.listNamespaces(Namespace.of("jdeep")).size());
            c.dropTable(nt, true);
            c.dropNamespace(nested);
            c.dropNamespace(Namespace.of("jdeep"));
        } else if (args[2].equals("ctas")) {
            // CREATE TABLE AS SELECT's way (ADR-0124): a staged create, its rows appended in the transaction, and the
            // table made by the transaction's one commit.
            TableIdentifier t = TableIdentifier.of(Namespace.of("javans"), "ctas");
            var tx = c.buildTable(t, SCHEMA).withProperty("format-version", "2").createTransaction();
            tx.newAppend().appendFile(writeFileIn(tx.table(), 0, 7)).commit();
            tx.commitTransaction();
            Table table = c.loadTable(t);
            System.out.println("ctas-rows " + count(table));
            System.out.println("ctas-snapshots " + countSnapshots(table));
        } else if (args[2].equals("rtas")) {
            // CREATE OR REPLACE TABLE AS SELECT's way: the table replaced (a new schema, its old rows gone, its history
            // kept), its new rows appended in the transaction.
            TableIdentifier t = TableIdentifier.of(Namespace.of("javans"), "ctas");
            Schema wider = new Schema(
                Types.NestedField.required(1, "id", Types.LongType.get()),
                Types.NestedField.optional(2, "data", Types.StringType.get()),
                Types.NestedField.optional(3, "extra", Types.IntegerType.get()));
            var tx = c.buildTable(t, wider).replaceTransaction();
            tx.newAppend().appendFile(writeFileIn(tx.table(), 1000, 3)).commit();
            tx.commitTransaction();
            Table table = c.loadTable(t);
            System.out.println("rtas-rows " + count(table));
            System.out.println("rtas-columns " + table.schema().columns().size());
            System.out.println("rtas-snapshots " + countSnapshots(table));
            // createOrReplace, both ways: of a table that is not there, then of the one it made.
            TableIdentifier fresh = TableIdentifier.of(Namespace.of("javans"), "cor");
            for (int k = 0; k < 2; k++) {
                var cor = c.buildTable(fresh, SCHEMA).createOrReplaceTransaction();
                cor.newAppend().appendFile(writeFileIn(cor.table(), k * 10, 2)).commit();
                cor.commitTransaction();
            }
            System.out.println("cor-rows " + count(c.loadTable(fresh)));
        } else if (args[2].equals("calls")) {
            // Each other catalog call Iceberg Java's REST client makes (ADR-0124 §3): `call <name> ok`, or the
            // exception it met.
            Namespace ns = Namespace.of("callsns");
            TableIdentifier t = TableIdentifier.of(ns, "t1");
            // A HashMap: Iceberg Java's request builder asks the map for a null key, which Map.of's refuse.
            Map<String, String> owner = new HashMap<>();
            owner.put("owner", "check");
            call("create-namespace", () -> c.createNamespace(ns, owner));
            call("namespace-exists", () -> { if (!c.namespaceExists(ns)) throw new RuntimeException("not there"); });
            call("load-namespace", () -> { if (!c.loadNamespaceMetadata(ns).containsKey("owner")) throw new RuntimeException("no owner"); });
            // Refused by design, as S3 Tables does: a namespace keeps only its `owner`, set at its create.
            call("set-namespace-properties", () -> c.setProperties(ns, Map.of("k", "v")));
            call("remove-namespace-properties", () -> c.removeProperties(ns, java.util.Set.of("owner")));
            call("list-namespaces", () -> { if (!c.listNamespaces().contains(ns)) throw new RuntimeException("not listed"); });
            call("create-table", () -> c.createTable(t, SCHEMA));
            call("table-exists", () -> { if (!c.tableExists(t)) throw new RuntimeException("not there"); });
            call("list-tables", () -> { if (!c.listTables(ns).contains(t)) throw new RuntimeException("not listed"); });
            call("append", () -> { Table tb = c.loadTable(t); tb.newAppend().appendFile(writeFileIn(tb, 0, 3)).commit(); });
            call("update-schema", () -> c.loadTable(t).updateSchema().addColumn("more", Types.IntegerType.get()).commit());
            call("update-spec", () -> c.loadTable(t).updateSpec().addField("id").commit());
            call("replace-sort-order", () -> c.loadTable(t).replaceSortOrder().asc("id").commit());
            call("update-properties", () -> c.loadTable(t).updateProperties().set("p", "q").commit());
            call("tag", () -> { Table tb = c.loadTable(t); tb.manageSnapshots().createTag("v1", tb.currentSnapshot().snapshotId()).commit(); });
            call("branch", () -> { Table tb = c.loadTable(t); tb.manageSnapshots().createBranch("b1", tb.currentSnapshot().snapshotId()).commit(); });
            call("expire-snapshots", () -> c.loadTable(t).expireSnapshots().expireOlderThan(System.currentTimeMillis()).retainLast(1).commit());
            call("rename-table", () -> c.renameTable(t, TableIdentifier.of(ns, "t2")));
            call("register-table", () -> {
                Table tb = c.loadTable(TableIdentifier.of(ns, "t2"));
                String loc = ((HasTableOperations) tb).operations().current().metadataFileLocation();
                c.registerTable(TableIdentifier.of(ns, "t3"), loc);
            });
            call("drop-table-purge", () -> { if (!c.dropTable(TableIdentifier.of(ns, "t2"), true)) throw new RuntimeException("not dropped"); });
            call("drop-namespace-nonempty", () -> {
                c.createTable(TableIdentifier.of(ns, "t9"), SCHEMA);
                try {
                    c.dropNamespace(ns);
                    throw new RuntimeException("dropped with a table in it");
                } catch (org.apache.iceberg.exceptions.NamespaceNotEmptyException e) {
                    // as it should
                }
            });
            call("drop-namespace", () -> {
                c.dropTable(TableIdentifier.of(ns, "t9"), true);
                if (!c.dropNamespace(ns)) throw new RuntimeException("not dropped");
            });
        } else if (args[2].equals("write")) {
            Table table = c.loadTable(name);
            for (int f = 0; f < 3; f++) {
                table.newAppend().appendFile(writeFile(table, f * 100, 10)).commit();
            }
            table.refresh();
            // A deletion vector of the first file's positions 0 and 1, by Iceberg's own writer.
            List<DataFile> files = new ArrayList<>();
            for (FileScanTask t : table.newScan().planFiles()) files.add(t.file());
            files.sort((a, b) -> Long.compare(a.firstRowId(), b.firstRowId()));
            DataFile victim = files.get(0);
            OutputFileFactory factory = OutputFileFactory.builderFor(table, 1, 1).format(FileFormat.PUFFIN).build();
            BaseDVFileWriter dv = new BaseDVFileWriter(factory, path -> null);
            dv.delete(victim.location(), 0L, table.spec(), null);
            dv.delete(victim.location(), 1L, table.spec(), null);
            dv.close();
            DeleteWriteResult result = dv.result();
            var delta = table.newRowDelta();
            for (DeleteFile d : result.deleteFiles()) delta.addDeletes(d);
            delta.commit();
            table.refresh();
            // Each live row's id: its file's first row id plus its position. Files were appended in order, each of
            // ids 100 * f to 100 * f + 9, written in id order.
            for (int f = 0; f < files.size(); f++) {
                long firstId = files.get(f).firstRowId();
                for (int i = 0; i < 10; i++) {
                    if (f == 0 && i < 2) continue;
                    System.out.println("row " + (f * 100 + i) + " " + (firstId + i));
                }
            }
            print(table);
        } else if (args[2].equals("v2pos")) {
            // A v2 merge-on-read table of one file of ten rows (ADR-0140 §4, M36's B7); its deletes come in
            // `v2pos-delete`, once its compaction is off, so they stay delete files.
            TableIdentifier v2 = TableIdentifier.of(Namespace.of("javans"), "v2pos");
            Table table = c.buildTable(v2, SCHEMA).withProperty("format-version", "2")
                .withProperty("write.delete.mode", "merge-on-read").create();
            table.newAppend().appendFile(writeFile(table, 0, 10)).commit();
            table.refresh();
            print(table);
        } else if (args[2].equals("v2pos-delete")) {
            // Its file's positions 0 and 3 deleted by Iceberg's own position writer: positions only, no rows, as
            // merge-on-read deletes are written.
            Table table = c.loadTable(TableIdentifier.of(Namespace.of("javans"), "v2pos"));
            DataFile victim = null;
            for (FileScanTask t : table.newScan().planFiles()) victim = t.file();
            OutputFile out = table.io().newOutputFile(
                table.locationProvider().newDataLocation(UUID.randomUUID() + "-deletes.parquet"));
            PositionDeleteWriter<Record> w = Parquet.writeDeletes(out).withSpec(table.spec()).overwrite()
                .buildPositionWriter();
            try (w) {
                PositionDelete<Record> pd = PositionDelete.create();
                w.write(pd.set(victim.location(), 0L, null));
                w.write(pd.set(victim.location(), 3L, null));
            }
            table.newRowDelta().addDeletes(w.toDeleteFile()).commit();
            table.refresh();
            try (CloseableIterable<Record> rows = IcebergGenerics.read(table).build()) {
                for (Record r : rows) System.out.println("id " + r.getField("id"));
            }
            print(table);
        } else if (args[2].equals("dvmerge-create")) {
            // Its compaction disabled by the check next, before anything is written.
            TableIdentifier t = TableIdentifier.of(Namespace.of("javans"), "dvmerge");
            Table table = c.buildTable(t, PARTED)
                .withPartitionSpec(PartitionSpec.builderFor(PARTED).identity("part").build())
                .withProperty("format-version", "2").withProperty("write.delete.mode", "merge-on-read").create();
            System.out.println("format " + ((HasTableOperations) table).operations().current().formatVersion());
        } else if (args[2].equals("dvmerge-write")) {
            // a and b in partition 1, c in partition 2, ten rows each, c of about 2 MB (too large for compaction
            // at 1 MB, so it stays with its deletes); Java's position deletes of a's 0 and c's 1, then the table
            // upgraded to v3 and a deletion vector of c's 3 added, as a writer that did not merge c's older deletes
            // into it would. c then has both kinds, and v3's readers apply only its vector.
            Table table = c.loadTable(TableIdentifier.of(Namespace.of("javans"), "dvmerge"));
            DataFile a = writeParted(table, 0, 10, 1, 0);
            DataFile b = writeParted(table, 100, 10, 1, 0);
            DataFile cf = writeParted(table, 200, 10, 2, 400000);
            table.newAppend().appendFile(a).appendFile(b).appendFile(cf).commit();
            table.newRowDelta().addDeletes(positionDeletes(table, a, 0L)).addDeletes(positionDeletes(table, cf, 1L))
                .commit();
            table.updateProperties().set("format-version", "3").commit();
            table.refresh();
            OutputFileFactory factory = OutputFileFactory.builderFor(table, 1, 2).format(FileFormat.PUFFIN).build();
            BaseDVFileWriter dv = new BaseDVFileWriter(factory, path -> null);
            dv.delete(cf.location(), 3L, table.spec(), cf.partition());
            dv.close();
            var delta = table.newRowDelta();
            for (DeleteFile d : dv.result().deleteFiles()) delta.addDeletes(d);
            delta.commit();
            table.refresh();
            printDeletes(table);
        } else if (args[2].equals("dvmerge-read")) {
            printDeletes(c.loadTable(TableIdentifier.of(Namespace.of("javans"), "dvmerge")));
        } else if (args[2].equals("branches")) {
            // main, then a branch from it, then each in turn: every snapshot takes its row ids from the table's one
            // counter, whatever its ref.
            TableIdentifier t = TableIdentifier.of(Namespace.of("javans"), "branched");
            Table table = c.buildTable(t, SCHEMA).withProperty("format-version", "3").create();
            table.newAppend().appendFile(writeFile(table, 0, 5)).commit();
            table.manageSnapshots().createBranch("b").commit();
            table.newAppend().appendFile(writeFile(table, 100, 7)).toBranch("b").commit();
            table.newAppend().appendFile(writeFile(table, 10, 3)).commit();
            table.newAppend().appendFile(writeFile(table, 110, 2)).toBranch("b").commit();
            table.refresh();
            printRefs(table);
        } else if (args[2].equals("branches-read")) {
            printRefs(c.loadTable(TableIdentifier.of(Namespace.of("javans"), "branched")));
        } else if (args[2].equals("enckeys")) {
            // Iceberg's own encryption keys (ADR-0167): a v3 table given a key and a key it wraps, by Java's own
            // metadata builder and REST commit, then a snapshot naming one; a removal of a key in use refused.
            TableIdentifier t = TableIdentifier.of(Namespace.of("javans"), "enc");
            Table table = c.buildTable(t, SCHEMA).withProperty("format-version", "3").create();
            table.newAppend().appendFile(writeFile(table, 0, 5)).commit();
            TableOperations ops = ((HasTableOperations) table).operations();
            TableMetadata base = ops.refresh();
            ops.commit(base, TableMetadata.buildFrom(base)
                .addEncryptionKey(new BaseEncryptedKey("k1", ByteBuffer.wrap(new byte[] {0, 1, 2, 3}), null,
                    Map.of("kms", "test")))
                .addEncryptionKey(new BaseEncryptedKey("k2", ByteBuffer.wrap(new byte[] {4, 5, 6}), "k1", Map.of()))
                .build());
            base = ops.refresh();
            ops.commit(base, TableMetadata.buildFrom(base)
                .setBranchSnapshot(KeyedSnapshots.keyed(base, "k2"), "main").build());
            Table loaded = c.loadTable(t);
            TableMetadata m = ((HasTableOperations) loaded).operations().current();
            List<String> ids = new ArrayList<>();
            for (var k : m.encryptionKeys()) ids.add(k.keyId() + ":" + (k.encryptedById() == null ? "-" : k.encryptedById()));
            System.out.println("keys " + String.join(",", ids));
            System.out.println("snapshot-key " + loaded.currentSnapshot().keyId());
            // Removing k2 (the snapshot's) or k1 (which wraps k2): each refused as a bad request, and both still there
            // after (the M51 exit review's 3 and 4).
            for (String id : new String[] {"k2", "k1"}) {
                base = ops.refresh();
                String outcome;
                try {
                    ops.commit(base, TableMetadata.buildFrom(base).removeEncryptionKey(id).build());
                    outcome = "taken";
                } catch (org.apache.iceberg.exceptions.BadRequestException e) {
                    outcome = "refused";
                } catch (RuntimeException e) {
                    outcome = e.getClass().getSimpleName();
                }
                System.out.println("remove-" + id + " " + outcome);
            }
            List<String> after = new ArrayList<>();
            for (var k : ops.refresh().encryptionKeys()) after.add(k.keyId());
            System.out.println("keys-after " + String.join(",", after));
            System.out.println("rows " + count(loaded));
        } else if (args[2].equals("engenc-create")) {
            // Two tables: `engenc`, Iceberg's default 16-byte keys and row groups of 1 MB, so that a merge of its
            // files writes several (the M52 exit review's I1); and `engenc32`, 32-byte keys.
            Table table = c.buildTable(TableIdentifier.of(Namespace.of("javans"), "engenc"), SCHEMA)
                .withProperty("format-version", "3").withProperty("write.parquet.row-group-size-bytes", "1048576")
                .create();
            c.buildTable(TableIdentifier.of(Namespace.of("javans"), "engenc32"), SCHEMA)
                .withProperty("format-version", "3").withProperty("encryption.data-key-length", "32").create();
            System.out.println("format " + ((HasTableOperations) table).operations().current().formatVersion());
        } else if (args[2].equals("engenc-write") || args[2].equals("engenc32-write")) {
            // Three files, each its own append, encrypted by the engine: `engenc`'s of 40000 rows, `engenc32`'s of 10.
            boolean big = args[2].equals("engenc-write");
            Table table = encryptedTable(c, big);
            int rows = big ? 40000 : 10;
            for (int f = 0; f < 3; f++) table.newAppend().appendFile(writeEncrypted(table, f * 100000L, rows)).commit();
            table.refresh();
            // Each row's id: its file's first row id plus its position.
            for (FileScanTask t : table.newScan().planFiles()) {
                long firstId = t.file().firstRowId();
                try (CloseableIterable<Record> rs = Parquet.read(((EncryptingFileIO) table.io()).newInputFile(t.file()))
                        .project(SCHEMA).createReaderFunc(fs -> GenericParquetReaders.buildReader(SCHEMA, fs)).build()) {
                    long i = 0;
                    for (Record r : rs) System.out.println("row " + r.getField("id") + " " + (firstId + i++));
                }
            }
            printEncrypted(table, false);
        } else if (args[2].equals("engenc-read") || args[2].equals("engenc32-read")) {
            printEncrypted(encryptedTable(c, args[2].equals("engenc-read")), true);
        } else if (args[2].equals("engdel-create")) {
            // Three tables Java's engine encrypts under 16-byte keys: `engdel2` (v2), `engdel3` and `engdv` (v3).
            for (String[] t : new String[][] {{"engdel2", "2"}, {"engdel3", "3"}, {"engdv", "3"}}) {
                c.buildTable(TableIdentifier.of(Namespace.of("javans"), t[0]), SCHEMA)
                    .withProperty("format-version", t[1]).create();
            }
            System.out.println("made true");
        } else if (args[2].endsWith("-write") && args[2].startsWith("eng") && !args[2].startsWith("engenc")) {
            // Three files of 10 rows, each its own append; then the table's deletes, each its own commit.
            String n = args[2].substring(0, args[2].indexOf('-'));
            Table table = EngineEncryptedTables.of(c.loadTable(TableIdentifier.of(Namespace.of("javans"), n)), 16);
            List<DataFile> data = new ArrayList<>();
            for (int f = 0; f < 3; f++) {
                DataFile d = writeEncrypted(table, f * 100000L, 10);
                table.newAppend().appendFile(d).commit();
                data.add(d);
            }
            if (n.equals("engdel2")) {
                // Rows 1 and 3 of the first file, and row 2 of the second, in two position delete files; id 200005.
                table.newRowDelta().addDeletes(org.apache.iceberg.data.EncryptedDeletes.positions(table, data.get(0), 1, 3))
                    .commit();
                table.newRowDelta().addDeletes(org.apache.iceberg.data.EncryptedDeletes.positions(table, data.get(1), 2))
                    .commit();
                table.newRowDelta().addDeletes(org.apache.iceberg.data.EncryptedDeletes.ids(table, 200005)).commit();
            } else if (n.equals("engdel3")) {
                table.newRowDelta().addDeletes(org.apache.iceberg.data.EncryptedDeletes.ids(table, 5, 100007)).commit();
            } else {
                // Rows 2 and 4 of the first file, as a deletion vector Java keeps no key for.
                table.newRowDelta().addDeletes(org.apache.iceberg.data.EncryptedDeletes.vector(table, data.get(0), 2, 4))
                    .commit();
            }
            table.refresh();
            printDeletes(table, !n.equals("engdel2"));
        } else if (args[2].endsWith("-read") && args[2].startsWith("eng") && !args[2].startsWith("engenc")) {
            String n = args[2].substring(0, args[2].indexOf('-'));
            Table table = EngineEncryptedTables.of(c.loadTable(TableIdentifier.of(Namespace.of("javans"), n)), 16);
            printDeletes(table, !n.equals("engdel2"));
        } else if (args[2].equals("read-v2pos")) {
            Table table = c.loadTable(TableIdentifier.of(Namespace.of("javans"), "v2pos"));
            try (CloseableIterable<Record> rows = IcebergGenerics.read(table).build()) {
                for (Record r : rows) System.out.println("id " + r.getField("id"));
            }
            print(table);
        } else {
            Table table = c.loadTable(name);
            try (CloseableIterable<Record> rows = IcebergGenerics.read(table).build()) {
                for (Record r : rows) System.out.println("id " + r.getField("id"));
            }
            print(table);
        }
    }

    /** For `main` and branch `b`: each live row's id, and each data file's first row id and rows. */
    static void printRefs(Table table) throws Exception {
        for (String ref : new String[] {"main", "b"}) {
            SnapshotRef r = table.refs().get(ref);
            try (CloseableIterable<Record> rows = IcebergGenerics.read(table).useSnapshot(r.snapshotId()).build()) {
                for (Record rec : rows) System.out.println("ref-id " + ref + " " + rec.getField("id"));
            }
            for (FileScanTask f : table.newScan().useRef(ref).planFiles()) {
                System.out.println("ref-file " + ref + " " + f.file().firstRowId() + " " + f.file().recordCount());
            }
        }
        print(table);
    }

    static void print(Table table) {
        TableMetadata m = ((HasTableOperations) table).operations().current();
        Snapshot s = table.currentSnapshot();
        System.out.println("format " + m.formatVersion());
        System.out.println("next-row-id " + m.nextRowId());
        System.out.println("operation " + s.operation());
        System.out.println("first-row-id " + s.firstRowId());
        int deletes = 0;
        for (FileScanTask t : table.newScan().planFiles()) deletes += t.deletes().size();
        System.out.println("deletes " + deletes);
    }
}

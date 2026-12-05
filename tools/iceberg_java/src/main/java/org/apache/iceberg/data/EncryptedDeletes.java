package org.apache.iceberg.data;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.apache.iceberg.DataFile;
import org.apache.iceberg.DeleteFile;
import org.apache.iceberg.FileFormat;
import org.apache.iceberg.FileScanTask;
import org.apache.iceberg.MetadataColumns;
import org.apache.iceberg.Schema;
import org.apache.iceberg.Table;
import org.apache.iceberg.data.parquet.GenericParquetReaders;
import org.apache.iceberg.deletes.BaseDVFileWriter;
import org.apache.iceberg.deletes.EqualityDeleteWriter;
import org.apache.iceberg.deletes.PositionDelete;
import org.apache.iceberg.deletes.PositionDeleteWriter;
import org.apache.iceberg.io.CloseableIterable;
import org.apache.iceberg.io.FileIO;
import org.apache.iceberg.io.InputFile;
import org.apache.iceberg.io.OutputFileFactory;
import org.apache.iceberg.parquet.Parquet;

/**
 * Delete files of a table its engine encrypts (cosmostore ADR-0171), written through Iceberg Java 1.10's own writer
 * factories as an engine writes them ({@code GenericFileWriterFactory}, {@code BaseDVFileWriter}, with the table's
 * {@code OutputFileFactory}): each Parquet delete file under a key of its own, in its entry. And the table's rows read
 * as Spark's readers read them: every data and delete file a task names opened with its key. Iceberg's generic reader
 * opens a delete file by its path alone, so it cannot read an encrypted one. In this package for
 * {@code GenericFileWriterFactory}, which is not public.
 */
public final class EncryptedDeletes {
    private EncryptedDeletes() {}

    private static GenericFileWriterFactory writers(Table table) {
        return GenericFileWriterFactory.builderFor(table)
            .dataFileFormat(FileFormat.PARQUET)
            .deleteFileFormat(FileFormat.PARQUET)
            .equalityFieldIds(new int[] {1})
            .equalityDeleteRowSchema(table.schema().select("id"))
            .build();
    }

    private static OutputFileFactory files(Table table, FileFormat format) {
        return OutputFileFactory.builderFor(table, 1, System.nanoTime()).format(format).build();
    }

    /** A position delete file naming `positions` of `data`. */
    public static DeleteFile positions(Table table, DataFile data, long... positions) throws Exception {
        PositionDeleteWriter<Record> w = writers(table)
            .newPositionDeleteWriter(files(table, FileFormat.PARQUET).newOutputFile(), table.spec(), null);
        try (w) {
            for (long pos : positions) {
                PositionDelete<Record> p = PositionDelete.create();
                w.write(p.set(data.location(), pos, null));
            }
        }
        return w.toDeleteFile();
    }

    /** An equality delete file on `id`, deleting `ids`. */
    public static DeleteFile ids(Table table, long... ids) throws Exception {
        Schema idOnly = table.schema().select("id");
        EqualityDeleteWriter<Record> w = writers(table)
            .newEqualityDeleteWriter(files(table, FileFormat.PARQUET).newOutputFile(), table.spec(), null);
        try (w) {
            for (long id : ids) {
                GenericRecord r = GenericRecord.create(idOnly);
                r.setField("id", id);
                w.write(r);
            }
        }
        return w.toDeleteFile();
    }

    /** A deletion vector of `positions` of `data` (v3), as Java's engine writes one: its key kept nowhere. */
    public static DeleteFile vector(Table table, DataFile data, long... positions) throws Exception {
        BaseDVFileWriter w = new BaseDVFileWriter(files(table, FileFormat.PUFFIN), path -> null);
        try (w) {
            for (long pos : positions) w.delete(data.location(), pos, table.spec(), null);
        }
        return w.result().deleteFiles().get(0);
    }

    /** Opens each delete file with its key, as Spark's readers do. */
    static final class KeyedDeleteFilter extends GenericDeleteFilter {
        private final FileIO io;

        KeyedDeleteFilter(FileIO io, FileScanTask task, Schema tableSchema, Schema requested) {
            super(io, task, tableSchema, requested);
            this.io = io;
        }

        @Override
        protected InputFile loadInputFile(DeleteFile deleteFile) {
            return io.newInputFile(deleteFile);
        }
    }

    /** The table's live rows, each `{id, row id}` (the row id null in a v2 table), its deletes applied. */
    public static List<long[]> rows(Table table, boolean rowIds) throws Exception {
        Schema projection = rowIds
            ? new Schema(table.schema().findField("id"), MetadataColumns.ROW_ID)
            : new Schema(table.schema().findField("id"));
        List<long[]> out = new ArrayList<>();
        try (CloseableIterable<FileScanTask> tasks = table.newScan().planFiles()) {
            for (FileScanTask task : tasks) {
                KeyedDeleteFilter filter = new KeyedDeleteFilter(table.io(), task, table.schema(), projection);
                Schema read = filter.requiredSchema();
                // The file's first row id as the reader's constant, as `V3Check.printEncrypted` reads it.
                Map<Integer, Object> constants = new HashMap<>();
                if (rowIds) constants.put(MetadataColumns.ROW_ID.fieldId(), task.file().firstRowId());
                CloseableIterable<Record> rows = Parquet.read(table.io().newInputFile(task.file()))
                    .project(read)
                    .createReaderFunc(fs -> GenericParquetReaders.buildReader(read, fs, constants))
                    .build();
                try (CloseableIterable<Record> kept = filter.filter(rows)) {
                    for (Record r : kept) {
                        Object rowId = rowIds ? r.getField("_row_id") : null;
                        out.add(new long[] {(Long) r.getField("id"), rowId == null ? -1 : (Long) rowId});
                    }
                }
            }
        }
        return out;
    }
}

package com.neogamelab.neostation

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.security.MessageDigest
import java.util.concurrent.CancellationException
import java.util.concurrent.ConcurrentHashMap

/**
 * Mirroring adapter for hakuX's save-only DocumentsProvider.
 *
 * NeoStation's sync engine uses java.io.File, so the provider tree is copied
 * into private storage while hakuX is closed. The mirror is copied back before
 * launch; the hakuX provider remains authoritative at both boundaries.
 */
class HakuXSafBridge(private val context: Context) {
  private data class SafChild(
    val uri: Uri,
    val name: String,
    val directory: Boolean
  )

  private val mirrorRoot = File(context.filesDir, "hakux-saf-mirrors")

  fun prepare(treeUriString: String): String {
    val treeUri = requireHakuXTree(treeUriString)
    mirrorRoot.mkdirs()
    val name = sha256(treeUri.toString())
    val target = File(mirrorRoot, name)
    replaceMirrorFromProvider(treeUri, target)
    return target.absolutePath
  }

  fun sync(
    treeUriString: String,
    mirrorPath: String,
    toProvider: Boolean,
    operationId: String
  ) {
    val treeUri = requireHakuXTree(treeUriString)
    val mirror = File(mirrorPath).canonicalFile
    val root = mirrorRoot.canonicalFile
    require(mirror != root && mirror.parentFile == root) {
      "The hakuX mirror is outside NeoStation storage"
    }
    checkCancellation(operationId)
    try {
      if (toProvider) {
        replaceProviderFromMirror(treeUri, mirror, operationId)
      } else {
        replaceMirrorFromProvider(treeUri, mirror, operationId)
      }
    } finally {
      cancelledOperations.remove(operationId)
    }
  }

  fun removeMirror(mirrorPath: String) {
    val mirror = File(mirrorPath).canonicalFile
    val root = mirrorRoot.canonicalFile
    require(mirror != root && mirror.parentFile == root) {
      "The hakuX mirror is outside NeoStation storage"
    }
    if (!mirror.deleteRecursively() && mirror.exists()) {
      error("Could not remove the hakuX save mirror")
    }
  }

  fun extractXboxTitleInfo(uriString: String): Map<String, String>? {
    val uri = if (uriString.startsWith("content://") || uriString.startsWith("file://")) {
      Uri.parse(uriString)
    } else {
      Uri.fromFile(File(uriString))
    }
    return context.contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
      FileInputStream(pfd.fileDescriptor).use { input ->
        xboxTitleInfo(input.channel)
      }
    }
  }

  private fun replaceMirrorFromProvider(
    treeUri: Uri,
    target: File,
    operationId: String? = null
  ) {
    val rootDocument = documentUri(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
    val temporary = File(target.parentFile, ".${target.name}.tmp-${android.os.Process.myPid()}")
    temporary.deleteRecursively()
    check(temporary.mkdirs()) { "Could not create the temporary hakuX mirror" }
    try {
      copyProviderDirectory(treeUri, rootDocument, temporary, operationId)
      normalizeSaveSlots(temporary)
      checkCancellation(operationId)
      target.parentFile?.mkdirs()
      val old = File(target.parentFile, "${target.name}.old")
      old.deleteRecursively()
      if (target.exists() && !target.renameTo(old)) {
        error("Could not replace the hakuX mirror")
      }
      if (!temporary.renameTo(target)) {
        old.renameTo(target)
        error("Could not activate the hakuX mirror")
      }
      old.deleteRecursively()
    } finally {
      temporary.deleteRecursively()
    }
  }

  private fun normalizeSaveSlots(mirror: File) {
    val titleIds = mirror.listFiles()
      ?.filter { it.isDirectory && TITLE_ID.matches(it.name) }
      .orEmpty()
    for (title in titleIds) {
      val saveFiles = title.listFiles()
        ?.filter { it.isFile && isSaveSlotFile(it.name) }
        .orEmpty()
      if (saveFiles.isEmpty()) continue
      val slot = title.listFiles()
        ?.firstOrNull { it.isDirectory }
        ?: File(title, "neostation").also {
          check(it.mkdir() || it.isDirectory) {
            "Could not create the hakuX save slot"
          }
        }
      for (file in saveFiles) {
        val destination = File(slot, file.name)
        if (destination.exists()) {
          if (!file.delete()) {
            error("Could not discard duplicate ${file.name}")
          }
        } else if (!file.renameTo(destination)) {
          error("Could not organize ${file.name} into a hakuX save slot")
        }
      }
    }
  }

  private fun isSaveSlotFile(name: String): Boolean {
    if (name.equals("SaveMeta.xbx", ignoreCase = true)) return true
    if (name.equals("DEFAULTE", ignoreCase = true)) return true
    return name == "saveimage.xbx"
  }

  private fun copyProviderDirectory(
    treeUri: Uri,
    parentUri: Uri,
    target: File,
    operationId: String?
  ) {
    for (child in children(treeUri, parentUri)) {
      checkCancellation(operationId)
      val local = File(target, child.name)
      if (child.directory) {
        check(local.mkdir() || local.isDirectory) {
          "Could not create ${local.path}"
        }
        copyProviderDirectory(treeUri, child.uri, local, operationId)
      } else {
        context.contentResolver.openInputStream(child.uri)?.use { input ->
          FileOutputStream(local).use { output ->
            copyStream(input, output, operationId)
          }
        } ?: error("Could not read ${child.name}")
      }
    }
  }

  private fun replaceProviderFromMirror(
    treeUri: Uri,
    mirror: File,
    operationId: String
  ) {
    if (!mirror.isDirectory) error("The hakuX mirror does not exist")
    val rootDocument = documentUri(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
    syncProviderDirectory(treeUri, rootDocument, mirror, operationId)
  }

  private fun syncProviderDirectory(
    treeUri: Uri,
    parentUri: Uri,
    source: File,
    operationId: String
  ) {
    val localEntries = source.listFiles()
      ?: error("Could not enumerate ${source.path}; no provider changes were made")
    val localFiles = localEntries.filterNot(::isSyncArtifact)
    val localNames = localFiles.associateBy { it.name.lowercase() }
    val existing = children(treeUri, parentUri)
    val current = existing.associateBy { it.name.lowercase() }
    for (local in localFiles) {
      checkCancellation(operationId)
      val localName = local.name.lowercase()
      var child = current[localName]
      if (child != null && local.isDirectory != child.directory) {
        error("Cannot replace ${child.name}: file and directory types differ")
      }
      if (child == null) {
        val mime = if (local.isDirectory) {
          DocumentsContract.Document.MIME_TYPE_DIR
        } else {
          "application/octet-stream"
        }
        val uri = DocumentsContract.createDocument(
          context.contentResolver,
          parentUri,
          mime,
          local.name
        ) ?: error("Could not create ${local.name}")
        child = SafChild(uri, local.name, local.isDirectory)
      }
      if (local.isDirectory) {
        syncProviderDirectory(treeUri, child.uri, local, operationId)
      } else {
        if (filesEqual(child.uri, local, operationId)) continue
        replaceProviderFile(child, local, operationId)
      }
    }
    for (child in existing) {
      checkCancellation(operationId)
      if (child.name.lowercase() !in localNames &&
        !DocumentsContract.deleteDocument(context.contentResolver, child.uri)
      ) {
        error("Could not delete ${child.name}")
      }
    }
  }

  private fun replaceProviderFile(
    existing: SafChild,
    local: File,
    operationId: String
  ) {
    val backup = File.createTempFile(
      ".${existing.name}.",
      ".backup",
      context.cacheDir
    )
    try {
      context.contentResolver.openInputStream(existing.uri)?.use { input ->
        FileOutputStream(backup).use { output -> input.copyTo(output) }
      } ?: error("Could not preserve ${existing.name}")

      checkCancellation(operationId)
      try {
        writeProviderFile(existing.uri, local, operationId)
        if (!filesEqual(existing.uri, local, operationId)) {
          error("Could not verify ${existing.name}")
        }
      } catch (e: Exception) {
        runCatching {
          writeProviderFile(existing.uri, backup, null)
        }
        throw e
      }
    } finally {
      backup.delete()
    }
  }

  private fun writeProviderFile(uri: Uri, source: File, operationId: String?) {
    context.contentResolver.openOutputStream(uri, "wt")?.use { output ->
      FileInputStream(source).use { input ->
        copyStream(input, output, operationId)
      }
    } ?: error("Could not write the hakuX save document")
  }

  private fun isSyncArtifact(file: File): Boolean {
    val name = file.name.lowercase()
    return name.endsWith(".neosync.bak") ||
      name.endsWith(".neosync-partial") ||
      ".romm-conflict-" in name ||
      ".romm-local-" in name ||
      ".romm-first-" in name ||
      name.endsWith(".romm-local-last")
  }

  private fun filesEqual(
    uri: Uri,
    local: File,
    operationId: String? = null
  ): Boolean {
    val input = context.contentResolver.openInputStream(uri) ?: return false
    var equal = true
    input.use { providerInput ->
      FileInputStream(local).use { localInput ->
        val providerBuffer = ByteArray(8192)
        val localBuffer = ByteArray(8192)
        while (equal) {
          checkCancellation(operationId)
          val providerCount = providerInput.read(providerBuffer)
          val localCount = localInput.read(localBuffer)
          if (providerCount != localCount) {
            equal = false
          } else if (providerCount < 0) {
            break
          } else if (!providerBuffer.contentEqualsAt(providerCount, localBuffer)) {
            equal = false
          }
        }
      }
    }
    return equal
  }

  private fun copyStream(
    input: InputStream,
    output: OutputStream,
    operationId: String?
  ) {
    val buffer = ByteArray(8192)
    while (true) {
      checkCancellation(operationId)
      val count = input.read(buffer)
      if (count < 0) return
      output.write(buffer, 0, count)
    }
  }

  private fun checkCancellation(operationId: String?) {
    if (operationId != null && cancelledOperations.contains(operationId)) {
      throw CancellationException("hakuX SAF synchronization was cancelled")
    }
  }

  private fun ByteArray.contentEqualsAt(length: Int, other: ByteArray): Boolean {
    for (index in 0 until length) {
      if (this[index] != other[index]) return false
    }
    return true
  }

  private fun children(treeUri: Uri, parentUri: Uri): List<SafChild> {
    val parentId = DocumentsContract.getDocumentId(parentUri)
    val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
    val result = ArrayList<SafChild>()
    context.contentResolver.query(
      childrenUri,
      arrayOf(
        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
        DocumentsContract.Document.COLUMN_MIME_TYPE
      ),
      null,
      null,
      null
    )?.use { cursor ->
      val idIndex = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
      val nameIndex = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
      val mimeIndex = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_MIME_TYPE)
      while (cursor.moveToNext()) {
        val id = cursor.getString(idIndex)
        val name = cursor.getString(nameIndex)
        if (name.startsWith('.')) continue
        result += SafChild(
          documentUri(treeUri, id),
          name,
          cursor.getString(mimeIndex) == DocumentsContract.Document.MIME_TYPE_DIR
        )
      }
    } ?: error("Could not list the hakuX save provider (it may be in use)")
    return result
  }

  private fun documentUri(treeUri: Uri, documentId: String): Uri =
    DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)

  private fun requireHakuXTree(value: String): Uri {
    val uri = Uri.parse(value)
    require(DocumentsContract.isTreeUri(uri)) { "Not a SAF tree URI" }
    require(
      uri.authority == "com.rfandango.haku_x.saves" ||
        uri.authority == "com.rfandango.haku_x.debug.saves"
    ) { "Not a hakuX save provider URI" }
    require(
      DocumentsContract.getTreeDocumentId(uri).equals("udata", ignoreCase = true)
    ) { "The hakuX UDATA root must be selected" }
    return uri
  }

  private fun xboxTitleInfo(channel: FileChannel): Map<String, String>? {
    val xbeStart = if (read(channel, 0, 4)?.int == XBE_MAGIC) {
      0L
    } else {
      val partition = PARTITIONS.firstOrNull { isXboxVolume(channel, it) } ?: return null
      val descriptor = read(channel, partition + VOLUME + MAGIC.length, 8) ?: return null
      val rootSector = descriptor.int.toLong() and MASK
      val rootSize = descriptor.int.toLong() and MASK
      if (rootSize <= 0 || rootSize > 256 * 1024) return null
      val directory = read(channel, partition + rootSector * SECTOR, rootSize.toInt())
        ?: return null
      val entry = findEntry(directory, "default.xbe") ?: return null
      partition + entry * SECTOR
    }

    val header = read(channel, xbeStart, 0x178) ?: return null
    if (header.getInt(0) != XBE_MAGIC) return null
    val headerSize = header.getInt(0x108).toLong() and MASK
    if (headerSize < 0x178 || headerSize > MAX_HEADER) return null
    val xbe = read(channel, xbeStart, headerSize.toInt()) ?: return null
    val base = xbe.getInt(0x104).toLong() and MASK
    val certificate = xbe.getInt(0x118).toLong() and MASK
    val certOffset = certificate - base
    if (certOffset < 0 || certOffset + 0x5c > xbe.capacity()) return null
    val at = certOffset.toInt()
    val titleId = xbe.getInt(at + 8).toLong() and MASK
    if (titleId == 0L) return null
    val chars = CharArray(40)
    for (i in chars.indices) chars[i] = xbe.getChar(at + 0x0c + i * 2)
    val titleName = String(chars).substringBefore('\u0000').trim()
    return buildMap {
      put("titleId", titleId.toString(16).padStart(8, '0'))
      if (titleName.isNotEmpty()) put("titleName", titleName)
    }
  }

  private fun isXboxVolume(channel: FileChannel, partition: Long): Boolean {
    val bytes = read(channel, partition + VOLUME, MAGIC.length) ?: return false
    return String(ByteArray(MAGIC.length) { bytes.get(it) }, Charsets.US_ASCII) == MAGIC
  }

  private fun findEntry(directory: ByteBuffer, target: String): Long? {
    fun search(offset: Int, depth: Int): Long? {
      if (depth > 64 || offset < 0 || offset + 14 > directory.capacity()) return null
      val left = directory.getShort(offset).toInt() and 0xffff
      val right = directory.getShort(offset + 2).toInt() and 0xffff
      val sector = directory.getInt(offset + 4).toLong() and MASK
      val nameLength = directory.get(offset + 13).toInt() and 0xff
      if (offset + 14 + nameLength > directory.capacity()) return null
      val name = String(ByteArray(nameLength) {
        directory.get(offset + 14 + it)
      }, Charsets.US_ASCII)
      if (name.equals(target, ignoreCase = true)) return sector
      if (left != 0 && left != 0xffff) {
        search(left * 4, depth + 1)?.let { return it }
      }
      if (right != 0 && right != 0xffff) {
        search(right * 4, depth + 1)?.let { return it }
      }
      return null
    }
    return search(0, 0)
  }

  private fun read(channel: FileChannel, position: Long, length: Int): ByteBuffer? {
    if (length <= 0) return null
    val buffer = ByteBuffer.allocate(length).order(ByteOrder.LITTLE_ENDIAN)
    var at = position
    while (buffer.hasRemaining()) {
      val count = channel.read(buffer, at)
      if (count <= 0) return null
      at += count
    }
    buffer.flip()
    return buffer
  }

  private fun sha256(value: String): String =
    MessageDigest.getInstance("SHA-256")
      .digest(value.toByteArray())
      .joinToString("") { "%02x".format(it.toInt() and 0xff) }
      .take(24)

  companion object {
    private val cancelledOperations = ConcurrentHashMap.newKeySet<String>()

    fun cancel(operationId: String) {
      cancelledOperations += operationId
    }

    private const val SECTOR = 2048L
    private const val VOLUME = 0x10000L
    private const val MAGIC = "MICROSOFT*XBOX*MEDIA"
    private const val XBE_MAGIC = 0x48454258
    private const val MASK = 0xffffffffL
    private const val MAX_HEADER = 4L * 1024L * 1024L
    private val TITLE_ID = Regex("[0-9a-fA-F]{8}")
    private val PARTITIONS = longArrayOf(0, 0x18300000, 0xfd90000, 0x2080000)
  }
}

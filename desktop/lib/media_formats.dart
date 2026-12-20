import 'package:path/path.dart' as p;

enum MediaKind { photo, recording, video }

typedef ContentFileTotals = ({
  int documents,
  int emptyDocuments,
  int photos,
  int recordings,
  int videos,
});

abstract final class MediaFormats {
  static const photos = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.bmp',
    '.gif',
    '.tif',
    '.tiff',
    '.avif',
  };
  static const recordings = {
    '.wav',
    '.mp3',
    '.m4a',
    '.aac',
    '.flac',
    '.ogg',
    '.opus',
    '.wma',
  };
  static const videos = {'.mp4', '.mov', '.m4v', '.mkv', '.webm', '.avi'};
  static const extensions = {...photos, ...recordings, ...videos};

  static MediaKind? kindOf(String path) {
    final extension = p.windows.extension(path).toLowerCase();
    if (photos.contains(extension)) return MediaKind.photo;
    if (recordings.contains(extension)) return MediaKind.recording;
    if (videos.contains(extension)) return MediaKind.video;
    return null;
  }
}

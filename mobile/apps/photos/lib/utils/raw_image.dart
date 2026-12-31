const Set<String> _rawImageExtensions = {
  'arw', 'sr2', 'srf', // Sony
  'cr2', 'cr3', 'crw', // Canon
  'nef', 'nrw', // Nikon
  'dng', // Adobe/generic
  'orf', // Olympus
  'raf', // Fuji
  'rw2', // Panasonic
  'pef', // Pentax
  'srw', // Samsung
  '3fr', 'fff', // Hasselblad
  'rwl', // Leica
  'x3f', // Sigma
  'iiq', // Phase One
  'kdc', 'dcr', // Kodak
  'mrw', // Minolta
  'erf', // Epson
  'mef', // Mamiya
  'raw', // Generic
};

bool isRawImageExtension(String extension) =>
    _rawImageExtensions.contains(extension.toLowerCase());

bool isRawImageName(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && isRawImageExtension(name.substring(dot + 1));
}

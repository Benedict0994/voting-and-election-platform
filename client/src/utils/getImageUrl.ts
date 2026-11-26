export function getImageUrl(imagePath: string) {
  if (!imagePath) return "";

  if (/^https?:\/\//i.test(imagePath)) {
    return imagePath;
  }

  return `http://localhost:5000/${imagePath.replace(/^\/+/, "")}`;
}

/// CLI 控制协议专用异常：message 直接回给客户端。
class CliCommandException implements Exception {
  final String message;
  CliCommandException(this.message);
  @override
  String toString() => message;
}

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'firebase_options.dart';
import 'pages/admin_home_page.dart';
import 'pages/admin_athletes_statistics_list_page.dart';
import 'pages/admin_checkin_ranking_page.dart';
import 'pages/admin_coach_evaluations_page.dart';
import 'pages/athlete_agenda_page.dart';
import 'pages/athlete_dashboard_page.dart';
import 'pages/athlete_financial_page.dart';
import 'pages/athlete_statistics_page.dart';
import 'pages/athlete_coach_evaluation_page.dart';
import 'pages/athlete_messages_page.dart';
import 'pages/awards_page.dart';
import 'pages/chat_rooms_page.dart';
import 'pages/complete_profile_page.dart';
import 'coach/pages/coach_received_evaluations_page.dart';
import 'coach/pages/coach_messages_page.dart';
import 'pages/dashboard_router_page.dart';
import 'pages/login_page.dart';
import 'pages/force_password_change_page.dart';
import 'pages/profiles_page.dart';
import 'services/auth_service.dart';
import 'services/active_chat_service.dart';
import 'services/badge_service.dart';
import 'services/chat_service.dart';
import 'services/organization_context_service.dart';
import 'services/push_token_service.dart';
import 'services/role_service.dart';
import 'theme/olympus_theme.dart';
import 'widgets/financial_access_gate.dart';

final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
    FlutterLocalNotificationsPlugin();

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

const FlutterSecureStorage _secureStorage = FlutterSecureStorage();

bool _handledInitialMessage = false;
Map<String, dynamic>? _pendingNotificationData;
String? _lastChatNotificationRoomId;
DateTime? _lastChatNotificationNavigationAt;
bool _notificationSettingsWarningShown = false;

Future<void> _warnIfIosNotificationsAreDisabled(BuildContext context) async {
  if (kIsWeb || !Platform.isIOS || _notificationSettingsWarningShown) return;

  final settings = await FirebaseMessaging.instance.getNotificationSettings();
  if (settings.authorizationStatus != AuthorizationStatus.denied) return;
  if (!context.mounted) return;

  _notificationSettingsWarningShown = true;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Ative as notificações'),
      content: Text(
        'As notificações do ${OlympusBrandingController.instance.branding.teamName} '
        'estão desativadas neste iPhone. '
        'Ative-as nos Ajustes para receber mensagens e avisos.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('Agora não'),
        ),
        FilledButton(
          onPressed: () async {
            Navigator.pop(dialogContext);
            await launchUrl(Uri.parse('app-settings:'));
          },
          child: const Text('Abrir Ajustes'),
        ),
      ],
    ),
  );
}

int _stableNotificationId(String value) {
  var hash = 0;
  for (final unit in value.codeUnits) {
    hash = ((hash * 31) + unit) & 0x7fffffff;
  }
  return 100000 + (hash % 800000);
}

const AndroidNotificationChannel channel = AndroidNotificationChannel(
  'messages_channel',
  'Messages',
  description: 'Canal de notificações do clube',
  importance: Importance.max,
  showBadge: true,
);

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  await _markChatPushDelivered(message.data, initializeSupabase: true);
}

Map<String, dynamic> _normalizedPushData(Map<String, dynamic> rawData) {
  final normalized = Map<String, dynamic>.from(rawData);
  final nested = rawData['data'];
  if (nested is Map) {
    normalized.addAll(Map<String, dynamic>.from(nested));
  } else if (nested is String && nested.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(nested);
      if (decoded is Map) {
        normalized.addAll(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // Alguns provedores enviam somente os campos no nivel principal.
    }
  }
  return normalized;
}

String? _chatRoomIdFromPush(Map<String, dynamic> rawData) {
  final data = _normalizedPushData(rawData);
  final type = (data['type'] ?? data['notification_type'] ?? '')
      .toString()
      .trim()
      .toLowerCase();
  final screen =
      (data['screen'] ?? data['route'] ?? '').toString().trim().toLowerCase();
  final isChatPush = type == 'message' ||
      type == 'chat_message' ||
      type == 'chat' ||
      screen == 'chat' ||
      screen == '/chat-rooms';
  if (!isChatPush) return null;
  final roomId = (data['roomId'] ??
          data['room_id'] ??
          data['threadId'] ??
          data['thread_id'])
      ?.toString()
      .trim();
  return roomId == null || roomId.isEmpty ? null : roomId;
}

Future<void> _markChatPushDelivered(
  Map<String, dynamic> rawData, {
  bool initializeSupabase = false,
}) async {
  final roomId = _chatRoomIdFromPush(rawData);
  if (roomId == null) return;

  try {
    if (initializeSupabase) {
      try {
        Supabase.instance.client;
      } catch (_) {
        await Supabase.initialize(
          url: 'https://wucxbbspybemvkqgqtou.supabase.co',
          anonKey: 'sb_publishable_jfe15-g7mYFo0mSI9tuDtw_dI6qrnx4',
        );
      }
    }

    final client = Supabase.instance.client;
    if (client.auth.currentUser == null) return;
    await client.rpc(
      'mark_my_chat_messages_delivered_v1',
      params: {'p_room_id': roomId},
    );
  } catch (error) {
    debugPrint('Nao foi possivel confirmar a entrega do push: $error');
  }
}

bool _isBrokenAndroidEncryptedStorageError(Object error) {
  final text = error.toString();

  return text.contains('BadPaddingException') ||
      text.contains('BAD_DECRYPT') ||
      text.contains('Failed to unwrap key') ||
      text.contains('InvalidKeyException') ||
      text.contains('javax.crypto');
}

Future<void> _clearBrokenSecureStorage() async {
  if (kIsWeb || !Platform.isAndroid) return;

  try {
    await _secureStorage.deleteAll();
  } catch (e) {
    debugPrint('Erro ao limpar storage seguro: $e');
  }
}

Future<void> _initializeSupabase() async {
  try {
    await Supabase.initialize(
      url: 'https://wucxbbspybemvkqgqtou.supabase.co',
      anonKey: 'sb_publishable_jfe15-g7mYFo0mSI9tuDtw_dI6qrnx4',
    );
  } on PlatformException catch (e) {
    if (!_isBrokenAndroidEncryptedStorageError(e)) rethrow;

    await _clearBrokenSecureStorage();

    await Supabase.initialize(
      url: 'https://wucxbbspybemvkqgqtou.supabase.co',
      anonKey: 'sb_publishable_jfe15-g7mYFo0mSI9tuDtw_dI6qrnx4',
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && Platform.isAndroid) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  final imageCache = PaintingBinding.instance.imageCache;
  imageCache.maximumSize = 150;
  imageCache.maximumSizeBytes = 48 << 20;

  try {
    var firebaseReady = false;
    try {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
      firebaseReady = true;
    } catch (error) {
      debugPrint('Firebase indisponível na inicialização: $error');
    }

    if (firebaseReady && !kIsWeb) {
      FirebaseMessaging.onBackgroundMessage(
        _firebaseMessagingBackgroundHandler,
      );
    }

    try {
      await flutterLocalNotificationsPlugin.initialize(
        const InitializationSettings(
          android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          iOS: DarwinInitializationSettings(),
        ),
        onDidReceiveNotificationResponse: (NotificationResponse response) {
          final payload = response.payload;
          if (payload == null || payload.isEmpty) return;

          try {
            final data = Map<String, dynamic>.from(jsonDecode(payload) as Map);
            _navigateFromNotificationData(data);
          } catch (e) {
            debugPrint('Erro ao processar payload da notificaÃ§Ã£o local: $e');
          }
        },
      );

      await flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.createNotificationChannel(channel);

      // Remove reminders scheduled by older versions of the Financeiro page.
      // Push notifications are handled by the server and remain unaffected.
      const legacyFinancialTitles = {
        'Pagamento próximo do vencimento',
        'Pagamento vence hoje',
        'Pagamento em atraso',
      };
      for (final request in await flutterLocalNotificationsPlugin
          .pendingNotificationRequests()) {
        if (legacyFinancialTitles.contains(request.title)) {
          await flutterLocalNotificationsPlugin.cancel(request.id);
        }
      }
    } catch (error) {
      debugPrint('Notificações locais indisponíveis na inicialização: $error');
    }

    await _initializeSupabase();

    runApp(
      MultiProvider(
        providers: [Provider<AuthService>(create: (_) => AuthService())],
        child: const MyApp(),
      ),
    );
  } catch (e, s) {
    debugPrint('ERRO FATAL AO INICIAR APP: $e');
    debugPrint('$s');

    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Erro ao iniciar o aplicativo:\n\n$e',
                style: const TextStyle(color: Colors.white, fontSize: 14),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> initializeNotificationServicesForCompatibility() async {
  await flutterLocalNotificationsPlugin.initialize(
    InitializationSettings(
      android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
    ),
    onDidReceiveNotificationResponse: (NotificationResponse response) {
      final payload = response.payload;
      if (payload == null || payload.isEmpty) return;

      try {
        final data = Map<String, dynamic>.from(jsonDecode(payload) as Map);
        _navigateFromNotificationData(data);
      } catch (e) {
        debugPrint('Erro ao processar payload da notificação local: $e');
      }
    },
  );

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(channel);

  await _setupPushNotifications();
}

Future<void> _setupPushNotifications() async {
  if (kIsWeb) return;

  final messaging = FirebaseMessaging.instance;

  final settings = await messaging.requestPermission(
    alert: true,
    badge: true,
    sound: true,
    provisional: false,
  );

  debugPrint('Permissão push: ${settings.authorizationStatus}');

  await messaging.setAutoInitEnabled(true);

  await messaging.setForegroundNotificationPresentationOptions(
    alert: false,
    badge: true,
    sound: false,
  );

  FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
    debugPrint('Push em foreground: ${message.notification?.title}');

    await _markChatPushDelivered(message.data);
    final notification = message.notification;

    if (notification != null) {
      final data = _normalizedPushData(message.data);
      final type = (data['type'] ?? data['notification_type'] ?? '')
          .toString()
          .toLowerCase();
      final roomId = (data['roomId'] ??
              data['room_id'] ??
              data['threadId'] ??
              data['thread_id'])
          ?.toString();
      final isChatNotification =
          (type == 'message' || type == 'chat_message') &&
              roomId != null &&
              roomId.isNotEmpty;
      final isPrivateMessageNotification = isChatNotification ||
          type == 'platform_message' ||
          type == 'app_message';
      final visibleNotificationBody =
          isPrivateMessageNotification ? 'Nova mensagem' : notification.body;
      final payloadNotificationId = int.tryParse(
        (data['notification_id'] ??
                data['notificationId'] ??
                data['local_notification_id'] ??
                '')
            .toString(),
      );
      final notificationId = isChatNotification
          ? (payloadNotificationId ?? _stableNotificationId('chat_$roomId'))
          : _stableNotificationId(
              message.messageId ??
                  '${notification.title ?? ''}_${notification.body ?? ''}',
            );
      final groupKey = isChatNotification ? 'chat_$roomId' : null;

      if (isChatNotification && ActiveChatService.isRoomOpen(roomId)) {
        final chatService = ChatService();
        await chatService.dismissRoomNotification(roomId);
        await chatService.markRoomMessagesAsRead(roomId);
        await BadgeService.updateBadge();
        return;
      }

      await flutterLocalNotificationsPlugin.show(
        notificationId,
        notification.title,
        visibleNotificationBody,
        NotificationDetails(
          android: AndroidNotificationDetails(
            'messages_channel',
            'Messages',
            channelDescription: 'Canal de notificações do clube',
            importance: Importance.max,
            priority: Priority.high,
            groupKey: groupKey,
            setAsGroupSummary: false,
            tag: groupKey,
          ),
          iOS: DarwinNotificationDetails(threadIdentifier: groupKey),
        ),
        payload: jsonEncode(data),
      );
    }

    await BadgeService.updateBadge();
  });

  FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) async {
    await _markChatPushDelivered(message.data);
    debugPrint('Push aberto pelo usuário: ${message.messageId}');
    await BadgeService.updateBadge();
    _handleNotificationTap(message);
  });

  if (!_handledInitialMessage) {
    _handledInitialMessage = true;

    final initialMessage = await FirebaseMessaging.instance.getInitialMessage();

    if (initialMessage != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        await _markChatPushDelivered(initialMessage.data);
        _handleNotificationTap(initialMessage);
      });
    }
  }

  await PushTokenService.instance.init();
}

void _handleNotificationTap(RemoteMessage message) {
  debugPrint('Notification tap data: ${message.data}');
  _navigateFromNotificationData(message.data);
}

void _navigateFromNotificationData(Map<String, dynamic> data) {
  final type = (data['type'] ?? data['notification_type'] ?? '')
      .toString()
      .trim()
      .toLowerCase()
      .replaceAll('-', '_');

  final eventId = (data['eventId'] ?? data['event_id'])?.toString();
  final threadId = (data['threadId'] ??
          data['thread_id'] ??
          data['roomId'] ??
          data['room_id'])
      ?.toString();

  if (Supabase.instance.client.auth.currentSession == null ||
      navigatorKey.currentState == null) {
    _pendingNotificationData = Map<String, dynamic>.from(data);
    return;
  }

  _pendingNotificationData = null;

  const eventNotificationTypes = {
    'event',
    'new_event',
    'event_created',
    'event_reminder',
    'convocation',
    'convocation_reminder',
    'checkin',
    'checkin_open',
    'checkin_last_10',
  };

  if (eventNotificationTypes.contains(type)) {
    _openAthleteAgenda(eventId: eventId);
    return;
  }

  if (type.startsWith('financial_') ||
      type == 'financial' ||
      type == 'finance' ||
      type == 'financial_record' ||
      type == 'new_financial_record') {
    navigatorKey.currentState?.pushNamed('/athlete-financial');
    return;
  }

  if (type == 'admin_evaluation_pending' ||
      type == 'evaluation_pending' ||
      type == 'coach_evaluation_pending') {
    navigatorKey.currentState?.pushNamed('/admin-coach-evaluations');
    return;
  }

  if (type == 'coach_evaluation_approved' ||
      type == 'coach_evaluation_received' ||
      type == 'evaluation_approved') {
    navigatorKey.currentState?.pushNamed('/coach-received-evaluations');
    return;
  }

  if (type == 'athlete_coach_feedback' ||
      type == 'athlete_feedback' ||
      type == 'coach_feedback') {
    navigatorKey.currentState?.pushNamed('/athlete-statistics');
    return;
  }

  if (type == 'platform_message' ||
      type == 'app_message' ||
      type == 'admin_message') {
    unawaited(_openPlatformMessages());
    return;
  }

  if (type == 'message' || type == 'chat_message') {
    final cleanThreadId = threadId?.trim();
    final now = DateTime.now();
    final isDuplicateTap = cleanThreadId != null &&
        cleanThreadId.isNotEmpty &&
        _lastChatNotificationRoomId == cleanThreadId &&
        _lastChatNotificationNavigationAt != null &&
        now.difference(_lastChatNotificationNavigationAt!) <
            const Duration(seconds: 2);

    if (isDuplicateTap) return;

    _lastChatNotificationRoomId = cleanThreadId;
    _lastChatNotificationNavigationAt = now;

    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      '/chat-rooms',
      (route) => route.isFirst,
      arguments: {'roomId': cleanThreadId},
    );
    return;
  }
}

Future<void> _openPlatformMessages() async {
  final navigator = navigatorKey.currentState;
  final user = Supabase.instance.client.auth.currentUser;
  if (navigator == null || user == null) return;

  String primaryRole = 'athlete';
  try {
    final profile = await Supabase.instance.client
        .from('profiles')
        .select('user_type')
        .eq('id', user.id)
        .maybeSingle();
    primaryRole =
        (profile?['user_type'] ?? 'athlete').toString().trim().toLowerCase();
  } catch (_) {}

  if (navigatorKey.currentState == null) return;
  if (primaryRole == 'admin') {
    navigator.push(
      MaterialPageRoute(builder: (_) => const AthleteMessagesPage()),
    );
  } else if ({
    'coach',
    'treinador',
    'tecnico',
    'técnico',
  }.contains(primaryRole)) {
    navigator.push(
      MaterialPageRoute(builder: (_) => const CoachMessagesPage()),
    );
  } else {
    navigator.push(
      MaterialPageRoute(builder: (_) => const AthleteMessagesPage()),
    );
  }
}

void _flushPendingNotification() {
  final pendingData = _pendingNotificationData;
  if (pendingData == null) return;

  WidgetsBinding.instance.addPostFrameCallback((_) {
    Future<void>.delayed(const Duration(milliseconds: 500), () {
      _navigateFromNotificationData(pendingData);
    });
  });
}

void _openAthleteAgenda({String? eventId}) {
  final navigator = navigatorKey.currentState;

  if (navigator == null) {
    Future<void>.delayed(const Duration(milliseconds: 500), () {
      _openAthleteAgenda(eventId: eventId);
    });
    return;
  }

  navigator.pushNamed('/athlete-agenda', arguments: {'eventId': eventId});
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  DateTime? _lastResumeSyncAt;
  late final Listenable _brandingListenable;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _brandingListenable = Listenable.merge([
      OlympusBrandingController.instance,
      PublicAppBrandingController.instance,
    ]);
    unawaited(OlympusBrandingController.instance.initialize());
    unawaited(PublicAppBrandingController.instance.initialize());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;

    final now = DateTime.now();
    final lastSyncAt = _lastResumeSyncAt;
    if (lastSyncAt != null &&
        now.difference(lastSyncAt) < const Duration(seconds: 5)) {
      return;
    }

    _lastResumeSyncAt = now;
    unawaited(_syncServicesAfterResume());
  }

  Future<void> _syncServicesAfterResume() async {
    try {
      await Future.wait<void>([
        PushTokenService.instance.syncCurrentUserTokenIfPossible(),
        BadgeService.updateBadge(),
        ChatService().markMyPendingMessagesDelivered(),
      ]);
    } catch (error) {
      debugPrint('Falha ao sincronizar servicos ao retomar o app: $error');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _brandingListenable,
      builder: (context, _) {
        final branding = OlympusBrandingController.instance.branding;
        return MaterialApp(
          navigatorKey: navigatorKey,
          title: branding.teamName,
          debugShowCheckedModeBanner: false,
          builder: (context, child) => OlympusGlobalBackground(
            child: FinancialAccessGate(
              child: child ?? const SizedBox.shrink(),
            ),
          ),
          locale: const Locale('pt', 'BR'),
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('pt', 'BR'), Locale('en', 'US')],
          theme: branding.toThemeData(),
          initialRoute: '/',
          routes: {
            '/': (context) => const AppBootstrapPage(),
            '/login': (context) => const LoginPage(),
            '/profiles': (context) => const AdminOnlyProfilesRoute(),
            '/athlete-dashboard': (context) => const AthleteDashboardPage(),
            '/athlete-agenda': (context) => const AthleteAgendaPage(),
            '/athlete-financial': (context) => const AthleteFinancialPage(),
            '/athlete-statistics': (context) => const AthleteStatisticsPage(),
            '/complete-profile': (context) => const CompleteProfilePage(),
            '/dashboard': (context) => const DashboardRouterPage(),
            '/admin-home': (context) => const AdminHomePage(),
            '/awards': (context) => const AwardsPage(),
            '/admin-athletes-statistics': (context) =>
                const AdminAthletesStatisticsListPage(),
            '/admin-checkin-ranking': (context) =>
                const AdminCheckinRankingPage(),
            '/athlete-coach-evaluation': (context) =>
                const AthleteCoachEvaluationPage(),
            '/admin-coach-evaluations': (context) =>
                const AdminCoachEvaluationsPage(),
            '/coach-received-evaluations': (context) =>
                const CoachReceivedEvaluationsPage(),
            '/chat-rooms': (context) {
              final args = ModalRoute.of(context)?.settings.arguments;
              String? roomId;
              if (args is Map) {
                roomId = (args['roomId'] ?? args['room_id'] ?? args['threadId'])
                    ?.toString();
              }
              return ChatRoomsPage(initialRoomId: roomId);
            },
          },
        );
      },
    );
  }
}

class AppBootstrapPage extends StatefulWidget {
  const AppBootstrapPage({super.key});

  @override
  State<AppBootstrapPage> createState() => _AppBootstrapPageState();
}

class _AppBootstrapPageState extends State<AppBootstrapPage> {
  bool _isReady = false;
  bool _hasError = false;
  String _errorMessage = '';

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    try {
      await _setupPushNotifications().timeout(const Duration(seconds: 12));
    } on TimeoutException {
      debugPrint('Tempo limite ao configurar notificacoes; o app continuara.');
    } catch (e) {
      debugPrint('Erro no bootstrap do app: $e');

      if (_isBrokenAndroidEncryptedStorageError(e)) {
        await _clearBrokenSecureStorage();
      }
    } finally {
      if (!mounted) return;

      setState(() {
        _isReady = true;
        _hasError = false;
        _errorMessage = '';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_hasError) {
      return Scaffold(
        body: Stack(
          children: [
            Positioned.fill(
              child: OlympusBrandBackgroundImage(),
            ),
            Positioned.fill(
              child: Container(color: Colors.black.withOpacity(0.65)),
            ),
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline,
                      color: Colors.white,
                      size: 48,
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      'Erro ao iniciar o aplicativo',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _errorMessage,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (!_isReady) {
      return const PremiumLoadingScreen(text: 'Iniciando aplicativo...');
    }

    return const AuthWrapper();
  }
}

class PremiumLoadingScreen extends StatelessWidget {
  final String text;

  const PremiumLoadingScreen({super.key, required this.text});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          Positioned.fill(
            child: OlympusBrandBackgroundImage(),
          ),
          Positioned.fill(
            child: Container(color: Colors.black.withOpacity(0.55)),
          ),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x66102845),
                    Color(0x401E3A5F),
                    Color(0x99000000),
                  ],
                ),
              ),
            ),
          ),
          Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const CircularProgressIndicator(color: Color(0xFFFFD54F)),
                const SizedBox(height: 20),
                Text(
                  text,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class AuthWrapper extends StatefulWidget {
  const AuthWrapper({super.key});

  @override
  State<AuthWrapper> createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> {
  final _auth = Supabase.instance.client.auth;
  StreamSubscription<AuthState>? _organizationAuthSubscription;
  bool _initialAuthResolved = false;
  bool _postLoginServicesScheduled = false;

  @override
  void initState() {
    super.initState();

    _organizationAuthSubscription = _auth.onAuthStateChange.listen((state) {
      if (state.event == AuthChangeEvent.signedOut) {
        unawaited(OrganizationContextService.instance.reset());
        unawaited(OlympusBrandingController.instance.reset());
        return;
      }
      if (state.session != null &&
          (state.event == AuthChangeEvent.signedIn ||
              state.event == AuthChangeEvent.initialSession ||
              state.event == AuthChangeEvent.userUpdated)) {
        unawaited(
          OrganizationContextService.instance.refresh().then(
                (_) =>
                    OlympusBrandingController.instance.initialize(force: true),
              ),
        );
      }
    });

    Future<void>.delayed(const Duration(milliseconds: 1200), () {
      if (!mounted) return;

      setState(() {
        _initialAuthResolved = true;
      });
    });
  }

  @override
  void dispose() {
    _organizationAuthSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthState>(
      stream: _auth.onAuthStateChange,
      builder: (context, snapshot) {
        final hasSession =
            _auth.currentSession != null && _auth.currentUser != null;

        if (!_initialAuthResolved && !hasSession) {
          return const PremiumLoadingScreen(text: 'Restaurando sessão...');
        }

        if (hasSession) {
          final mustChangePassword =
              _auth.currentUser?.userMetadata?['must_change_password'] == true;
          if (mustChangePassword) {
            return const ForcePasswordChangePage();
          }

          if (!_postLoginServicesScheduled) {
            _postLoginServicesScheduled = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              PushTokenService.instance.syncCurrentUserTokenIfPossible();
              OlympusBrandingController.instance.initialize(force: true);
              BadgeService.updateBadge();
              ChatService().markMyPendingMessagesDelivered();
              _warnIfIosNotificationsAreDisabled(context);
              _flushPendingNotification();
            });
          }

          return const DashboardRouterPage();
        }

        _postLoginServicesScheduled = false;

        if (!_initialAuthResolved &&
            snapshot.connectionState == ConnectionState.waiting) {
          return const PremiumLoadingScreen(text: 'Restaurando sessão...');
        }

        return const LoginPage();
      },
    );
  }
}

class AdminOnlyProfilesRoute extends StatefulWidget {
  const AdminOnlyProfilesRoute({super.key});

  @override
  State<AdminOnlyProfilesRoute> createState() => _AdminOnlyProfilesRouteState();
}

class _AdminOnlyProfilesRouteState extends State<AdminOnlyProfilesRoute> {
  final supabase = Supabase.instance.client;
  final RoleService _roleService = RoleService();
  bool _isLoading = true;
  bool _isAdmin = false;

  @override
  void initState() {
    super.initState();
    _checkAccess();
  }

  Future<void> _checkAccess() async {
    try {
      final user = supabase.auth.currentUser;

      if (user == null) {
        if (mounted) {
          Navigator.pushNamedAndRemoveUntil(
            context,
            '/login',
            (route) => false,
          );
        }
        return;
      }

      // A conta pode ter Atleta como papel primario e Admin como papel
      // adicional. A rota precisa validar todos os papeis ativos, e nao apenas
      // profiles.user_type, para respeitar a troca de perfil do dashboard.
      final isAdmin = await _roleService.isCurrentUserAdmin();

      if (!mounted) return;

      if (!isAdmin) {
        Navigator.pushNamedAndRemoveUntil(
          context,
          '/dashboard',
          (route) => false,
        );
        return;
      }

      setState(() {
        _isAdmin = true;
        _isLoading = false;
      });
    } catch (_) {
      if (!mounted) return;

      Navigator.pushNamedAndRemoveUntil(
        context,
        '/dashboard',
        (route) => false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const PremiumLoadingScreen(text: 'Carregando...');
    }

    if (!_isAdmin) {
      return const SizedBox.shrink();
    }

    return const ProfilesPage();
  }
}

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import '../firebase_options.dart';
import '../models/notification_model.dart';
import '../models/party_model.dart';
import '../models/shop_model.dart';
import '../routes/app_routes.dart';
import '../state/inventory_state.dart';
import '../state/khata_state.dart';
import '../state/shop_state.dart';
import 'google_drive_service.dart';
import 'local_database_service.dart';
import 'security_service.dart';

/// Top-level background handler for Firebase Cloud Messaging (FCM).
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
    debugPrint('SmartKhata FCM background message: ${message.messageId}');
  } catch (_) {}
}

class NotificationService extends ChangeNotifier {
  static final NotificationService instance = NotificationService._();
  NotificationService._();

  final List<NotificationModel> _notifications = [];
  bool _hasSystemPermission = true;
  bool _listenersAttached = false;
  bool _localPluginInitialized = false;
  bool _fcmInitialized = false;
  bool _initialLoadCompleted = false;
  int _systemNotifCounter = 100;

  final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel _androidChannel =
      AndroidNotificationChannel(
    'smartkhata_alerts',
    'SmartKhata Store Alerts',
    description:
        'Real-time POS sales, low stock, udhar reminders, and backup notifications',
    importance: Importance.high,
  );

  List<NotificationModel> get notifications => List.unmodifiable(_notifications);
  int get unreadCount => _notifications.where((n) => !n.isRead).length;
  bool get hasSystemPermission => _hasSystemPermission;

  // Initialize and attach store event listeners
  void init() {
    if (!_listenersAttached) {
      _listenersAttached = true;
      // Listen to changes in inventory and khata to generate timely alerts
      InventoryState.instance.addListener(_onInventoryChanged);
      KhataState.instance.addListener(_onKhataChanged);
      GoogleDriveService.instance.addListener(_onDriveChanged);
      _initSystemNotifications();
    }

    // Generate initial live contextual notifications
    refreshContextualNotifications();
    _initialLoadCompleted = true;
  }

  /// Initializes Android system tray local notifications & requests Android 13+ permission.
  Future<void> _initSystemNotifications() async {
    if (kIsWeb || _localPluginInitialized) return;
    try {
      const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
      const darwinInit = DarwinInitializationSettings();
      const initSettings = InitializationSettings(
        android: androidInit,
        iOS: darwinInit,
      );

      await _localNotifications.initialize(initSettings);

      final androidImpl =
          _localNotifications.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (androidImpl != null) {
        await androidImpl.createNotificationChannel(_androidChannel);
        final granted = await androidImpl.requestNotificationsPermission();
        if (granted != null) {
          _hasSystemPermission = granted;
        }
      }
      _localPluginInitialized = true;
    } catch (e) {
      debugPrint('Local notifications init note: $e');
    }
  }

  /// Initializes Firebase Cloud Messaging (FCM) for remote push messages.
  Future<void> initFirebaseMessaging() async {
    if (_fcmInitialized) return;
    _fcmInitialized = true;
    try {
      await _initSystemNotifications();
      final messaging = FirebaseMessaging.instance;
      final settings = await messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        _hasSystemPermission = false;
      }

      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

      // Foreground FCM messages -> show in both in-app center & Android notification bar
      FirebaseMessaging.onMessage.listen((RemoteMessage message) {
        final title = message.notification?.title ??
            message.data['title']?.toString() ??
            'SmartKhata Alert';
        final body = message.notification?.body ??
            message.data['body']?.toString() ??
            '';
        if (body.isNotEmpty || title.isNotEmpty) {
          addNotification(
            title: title,
            message: body.isNotEmpty ? body : title,
            type: NotificationType.cloudBackup,
            route: AppRoutes.notifications,
          );
        }
      });

      // Background tap -> ensure message is logged in in-app Notification Center
      FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
        _recordRemoteMessageInApp(message);
      });

      final initialMsg = await messaging.getInitialMessage();
      if (initialMsg != null) {
        _recordRemoteMessageInApp(initialMsg);
      }
    } catch (e) {
      debugPrint('FCM init note: $e');
    }
  }

  void _recordRemoteMessageInApp(RemoteMessage message) {
    final title = message.notification?.title ??
        message.data['title']?.toString() ??
        'SmartKhata Alert';
    final body = message.notification?.body ??
        message.data['body']?.toString() ??
        '';
    if (body.isEmpty && title.isEmpty) return;

    final refId = message.messageId ?? '${title}_$body';
    final alreadyLogged = _notifications.any((n) => n.referenceId == refId);
    if (!alreadyLogged) {
      _notifications.insert(
        0,
        NotificationModel(
          id: 'fcm_${DateTime.now().millisecondsSinceEpoch}',
          title: title,
          message: body.isNotEmpty ? body : title,
          type: NotificationType.cloudBackup,
          timestamp: DateTime.now(),
          route: AppRoutes.notifications,
          referenceId: refId,
        ),
      );
      notifyListeners();
      LocalDatabaseService.instance.persistToDisk();
    }
  }

  /// Displays an Android/iOS system tray push notification (messaging-style banner).
  Future<void> _showSystemNotification({
    required String title,
    required String body,
    String? payload,
  }) async {
    if (kIsWeb || !_hasSystemPermission || !_localPluginInitialized) return;
    try {
      final androidDetails = AndroidNotificationDetails(
        _androidChannel.id,
        _androidChannel.name,
        channelDescription: _androidChannel.description,
        importance: Importance.high,
        priority: Priority.high,
        icon: '@mipmap/ic_launcher',
        styleInformation: BigTextStyleInformation(body),
      );
      const darwinDetails = DarwinNotificationDetails();
      final details = NotificationDetails(
        android: androidDetails,
        iOS: darwinDetails,
      );
      _systemNotifCounter++;
      await _localNotifications.show(
        _systemNotifCounter,
        title,
        body,
        details,
        payload: payload,
      );
    } catch (e) {
      debugPrint('System notification display note: $e');
    }
  }

  void _onInventoryChanged() {
    refreshContextualNotifications();
  }

  void _onKhataChanged() {
    refreshContextualNotifications();
  }

  void _onDriveChanged() {
    final drive = GoogleDriveService.instance;
    if (drive.lastBackupTime != null) {
      final existing = _notifications.any(
        (n) =>
            n.type == NotificationType.cloudBackup &&
            n.timestamp.difference(drive.lastBackupTime!).inMinutes.abs() < 5,
      );
      if (!existing) {
        addNotification(
          title: 'Cloud Backup Complete',
          message:
              'Your shop data has been safely backed up to Google Drive (${drive.formattedBackupSize}).',
          type: NotificationType.cloudBackup,
          route: AppRoutes.settings,
        );
      }
    }
  }

  // Generate real notifications based on actual shop state
  void refreshContextualNotifications() {
    final int previousCount = _notifications.length;
    final activeShop = ShopState.instance.activeShop;
    final lowStockItems = InventoryState.instance.products.where((p) => p.isLowStock || p.stockQty <= 3).toList();
    final debtors = KhataState.instance.customers.where((c) => c.balance > 0).toList();

    // 1. Low stock alerts
    for (final p in lowStockItems) {
      final exists = _notifications.any(
        (n) => n.type == NotificationType.stockAlert && n.referenceId == p.id,
      );
      if (!exists) {
        _notifications.insert(
          0,
          NotificationModel(
            id: 'notif_stock_${p.id}_${DateTime.now().millisecondsSinceEpoch}',
            title: 'Low Stock Alert: ${p.name}',
            message:
                p.stockQty == 0
                    ? 'This item is completely out of stock! Please restock immediately.'
                    : 'Only ${p.stockQty} ${p.unit} remaining in stock. Please place a reorder.',
            type: NotificationType.stockAlert,
            timestamp: DateTime.now().subtract(const Duration(minutes: 5)),
            route: AppRoutes.inventoryList,
            referenceId: p.id,
          ),
        );
      }
    }

    // 2. Pending Khata Debtors & Credit Limit Breach
    for (final c in debtors) {
      // Check credit limit breach first
      if (c.creditLimit != null && c.creditLimit! > 0 && c.balance > c.creditLimit!) {
        final breachExists = _notifications.any(
          (n) => n.type == NotificationType.creditLimitBreach && n.referenceId == c.id,
        );
        if (!breachExists) {
          _notifications.insert(
            0,
            NotificationModel(
              id: 'notif_limit_${c.id}_${DateTime.now().millisecondsSinceEpoch}',
              title: 'Credit Limit Exceeded: ${c.name}',
              message:
                  'Warning: ${c.name}\'s credit balance (PKR ${c.balance.toStringAsFixed(0)}) has exceeded their approved limit (PKR ${c.creditLimit!.toStringAsFixed(0)})!',
              type: NotificationType.creditLimitBreach,
              timestamp: DateTime.now().subtract(const Duration(minutes: 10)),
              route: AppRoutes.partyLedgerDetail,
              referenceId: c.id,
            ),
          );
        }
      }

      // Regular debtor alert
      final exists = _notifications.any(
        (n) => (n.type == NotificationType.paymentDue || n.type == NotificationType.creditLimitBreach) && n.referenceId == c.id,
      );
      if (!exists) {
        _notifications.insert(
          0,
          NotificationModel(
            id: 'notif_khata_${c.id}_${DateTime.now().millisecondsSinceEpoch}',
            title: 'Payment Due: ${c.name}',
            message:
                'PKR ${c.balance.toStringAsFixed(0)} pending receivable (${c.displayLocation.isNotEmpty ? c.displayLocation : "Customer Ledger"}). Send a payment reminder.',
            type: NotificationType.paymentDue,
            timestamp: DateTime.now().subtract(const Duration(minutes: 20)),
            route: AppRoutes.partyLedgerDetail,
            referenceId: c.id,
          ),
        );
      }
    }

    // 2b. Supplier Payable Due Alerts (Dena Baqi Hai - negative balance)
    final payableSuppliers =
        KhataState.instance.suppliers.where((s) => s.balance < 0).toList();
    for (final s in payableSuppliers) {
      final exists = _notifications.any(
        (n) =>
            n.type == NotificationType.supplierPayable &&
            n.referenceId == s.id,
      );
      if (!exists) {
        _notifications.insert(
          0,
          NotificationModel(
            id: 'notif_supplier_${s.id}_${DateTime.now().millisecondsSinceEpoch}',
            title: 'Supplier Payable Due: ${s.name}',
            message:
                'PKR ${s.balance.abs().toStringAsFixed(0)} payable to supplier (${s.displayLocation.isNotEmpty ? s.displayLocation : "Supplier Ledger"}). Tap to review or settle.',
            type: NotificationType.supplierPayable,
            timestamp: DateTime.now().subtract(const Duration(minutes: 15)),
            route: AppRoutes.partyLedgerDetail,
            referenceId: s.id,
          ),
        );
      }
    }

    // 3. Daily Sales & Profit Closing Alert
    final orders = KhataState.instance.orders;
    final now = DateTime.now();
    final todayOrders = orders.where((o) =>
      o.date.year == now.year &&
      o.date.month == now.month &&
      o.date.day == now.day
    ).toList();

    if (todayOrders.isNotEmpty) {
      final totalSales = todayOrders.fold(0.0, (sum, o) => sum + o.total);
      final totalCost = todayOrders.fold(0.0, (sum, o) =>
        sum + o.items.fold(0.0, (isum, i) => isum + (i.costPriceAtSale * i.quantity))
      );
      final netProfit = totalSales - totalCost;
      final todayDateStr = '${now.year}-${now.month}-${now.day}';

      final existingIndex = _notifications.indexWhere(
        (n) => n.type == NotificationType.saleSummary && n.referenceId == todayDateStr,
      );

      final message =
          'Today\'s Sales Summary: Gross sales PKR ${totalSales.toStringAsFixed(0)}, estimated profit PKR ${netProfit.toStringAsFixed(0)} (${todayOrders.length} completed orders).';

      if (existingIndex == -1) {
        _notifications.insert(
          0,
          NotificationModel(
            id: 'notif_sales_$todayDateStr',
            title: 'Daily Sales & Profit Closing',
            message: message,
            type: NotificationType.saleSummary,
            timestamp: DateTime.now(),
            route: AppRoutes.reports,
            referenceId: todayDateStr,
          ),
        );
      } else {
        final old = _notifications[existingIndex];
        _notifications[existingIndex] = NotificationModel(
          id: old.id,
          title: 'Daily Sales & Profit Closing',
          message: message,
          type: NotificationType.saleSummary,
          timestamp: DateTime.now(),
          isRead: old.isRead,
          route: AppRoutes.reports,
          referenceId: todayDateStr,
        );
      }

      // 3b. High-Value Bill (>= PKR 10,000) & Daily Milestone (>= PKR 25,000)
      for (final order in todayOrders) {
        if (order.total >= 10000) {
          final billExists = _notifications.any(
            (n) =>
                n.type == NotificationType.highValueMilestone &&
                n.referenceId == order.invoiceNo,
          );
          if (!billExists) {
            _notifications.insert(
              0,
              NotificationModel(
                id: 'notif_highbill_${order.invoiceNo}_${DateTime.now().millisecondsSinceEpoch}',
                title: 'High-Value Bill: #${order.invoiceNo}',
                message:
                    'Big sale of PKR ${order.total.toStringAsFixed(0)}${order.customerName != null ? " to ${order.customerName}" : ""}! (${order.items.length} item(s))',
                type: NotificationType.highValueMilestone,
                timestamp: DateTime.now(),
                route: AppRoutes.reports,
                referenceId: order.invoiceNo,
              ),
            );
          }
        }
      }

      if (totalSales >= 25000) {
        final milestoneId = 'milestone_$todayDateStr';
        final milestoneExists = _notifications.any(
          (n) =>
              n.type == NotificationType.highValueMilestone &&
              n.referenceId == milestoneId,
        );
        if (!milestoneExists) {
          _notifications.insert(
            0,
            NotificationModel(
              id: 'notif_$milestoneId',
              title: 'Daily Sales Milestone Reached!',
              message:
                  'Today\'s revenue crossed PKR 25,000! Current total: PKR ${totalSales.toStringAsFixed(0)} across ${todayOrders.length} orders.',
              type: NotificationType.highValueMilestone,
              timestamp: DateTime.now(),
              route: AppRoutes.reports,
              referenceId: milestoneId,
            ),
          );
        }
      }
    }

    // 3c. Dead / Slow-Moving Stock Alert (in stock > 0, no sales in last 30 days)
    final hasThirtyDayHistory =
        orders.any((o) => now.difference(o.date).inDays >= 30);
    if (hasThirtyDayHistory) {
      final soldLast30Days = <String>{};
      for (final o in orders) {
        if (now.difference(o.date).inDays <= 30) {
          for (final item in o.items) {
            soldLast30Days.add(item.product.id);
          }
        }
      }

      for (final p in InventoryState.instance.products) {
        if (p.stockQty > 0 && !soldLast30Days.contains(p.id)) {
          final exists = _notifications.any(
            (n) =>
                n.type == NotificationType.deadStock && n.referenceId == p.id,
          );
          if (!exists) {
            _notifications.insert(
              0,
              NotificationModel(
                id: 'notif_dead_${p.id}_${DateTime.now().millisecondsSinceEpoch}',
                title: 'Slow-Moving Stock: ${p.name}',
                message:
                    '${p.stockQty} ${p.unit} in stock with 0 sales in the last 30 days. Consider a discount to free up cash.',
                type: NotificationType.deadStock,
                timestamp: DateTime.now().subtract(const Duration(hours: 3)),
                route: AppRoutes.inventoryList,
                referenceId: p.id,
              ),
            );
          }
        }
      }
    }

    // 4. Cloud Backup Due Alert (if not backed up in 3+ days or never)
    final drive = GoogleDriveService.instance;
    final lastBackup = drive.lastBackupTime;
    final isDue = lastBackup == null || DateTime.now().difference(lastBackup).inDays >= 3;
    if (isDue) {
      final exists = _notifications.any(
        (n) => n.type == NotificationType.cloudBackup && n.referenceId == 'backup_due',
      );
      if (!exists) {
        final daysMsg = lastBackup == null
            ? 'No cloud backup has been created on Google Drive yet.'
            : 'No cloud backup created in the last ${DateTime.now().difference(lastBackup).inDays} days.';
        _notifications.insert(
          0,
          NotificationModel(
            id: 'notif_backup_due_${DateTime.now().millisecondsSinceEpoch}',
            title: 'Cloud Backup Due Alert',
            message: '$daysMsg Sync now to keep your shop ledger safe and secure.',
            type: NotificationType.cloudBackup,
            timestamp: DateTime.now().subtract(const Duration(hours: 2)),
            route: AppRoutes.settings,
            referenceId: 'backup_due',
          ),
        );
      }
    }

    // 5. Security status alert if App Lock is off
    if (!SecurityService.instance.isLockEnabled) {
      final exists = _notifications.any((n) => n.type == NotificationType.security);
      if (!exists) {
        _notifications.insert(
          0,
          NotificationModel(
            id: 'notif_sec_${DateTime.now().millisecondsSinceEpoch}',
            title: 'Terminal Security Alert',
            message:
                'App Lock is currently OFF for "${activeShop.name}". Secure cash registers and customer ledgers with a 4-Digit PIN.',
            type: NotificationType.security,
            timestamp: DateTime.now().subtract(const Duration(hours: 1)),
            route: AppRoutes.settings,
          ),
        );
      }
    }

    // 6. If notifications list is still empty, seed helpful shop baseline notifications
    if (_notifications.isEmpty) {
      _seedDefaultStoreAlerts(activeShop);
    }

    // Pop up newly triggered contextual alerts in Android system notification bar
    if (_initialLoadCompleted && _notifications.length > previousCount) {
      final newlyAdded = _notifications.length - previousCount;
      final limit = newlyAdded > 3 ? 3 : newlyAdded;
      for (int i = 0; i < limit; i++) {
        final n = _notifications[i];
        _showSystemNotification(
          title: n.title,
          body: n.message,
          payload: n.route,
        );
      }
    }

    notifyListeners();
  }

  void _seedDefaultStoreAlerts(ShopModel activeShop) {
    // 1. Store System Active
    _notifications.add(
      NotificationModel(
        id: 'seed_system_${activeShop.id}',
        title: 'Store System Ready: ${activeShop.name}',
        message: 'SmartKhata offline-first engine is running smoothly. Local database and encryption active.',
        type: NotificationType.security,
        timestamp: DateTime.now().subtract(const Duration(minutes: 15)),
        route: AppRoutes.settings,
      ),
    );

    // 2. Inventory Alert or Status
    final products = InventoryState.instance.products;
    final lowStock = products.where((p) => p.isLowStock || p.stockQty <= 3).toList();
    if (lowStock.isNotEmpty) {
      final p = lowStock.first;
      _notifications.add(
        NotificationModel(
          id: 'seed_stock_${p.id}',
          title: 'Low Stock Alert: ${p.name}',
          message: p.stockQty == 0
              ? 'This item is out of stock! Tap to reorder or add stock.'
              : 'Only ${p.stockQty} ${p.unit} remaining. Restock recommended.',
          type: NotificationType.stockAlert,
          timestamp: DateTime.now().subtract(const Duration(minutes: 30)),
          route: AppRoutes.inventoryList,
          referenceId: p.id,
        ),
      );
    } else {
      _notifications.add(
        NotificationModel(
          id: 'seed_stock_health',
          title: 'Inventory Tracking Active',
          message: products.isEmpty
              ? 'No products added yet. Tap to add your first product to catalog.'
              : '${products.length} product(s) tracked with safety stock thresholds.',
          type: NotificationType.stockAlert,
          timestamp: DateTime.now().subtract(const Duration(minutes: 35)),
          route: AppRoutes.inventoryList,
        ),
      );
    }

    // 3. Khata Ledger Alert
    final customers = KhataState.instance.customers;
    final debtor = customers.where((c) => c.balance > 0).firstOrNull;
    final advanceCust = customers.where((c) => c.balance < 0).firstOrNull;

    if (debtor != null) {
      _notifications.add(
        NotificationModel(
          id: 'seed_khata_${debtor.id}',
          title: 'Payment Due: ${debtor.name}',
          message: 'PKR ${debtor.balance.toStringAsFixed(0)} pending receivable. Tap to send WhatsApp reminder.',
          type: NotificationType.paymentDue,
          timestamp: DateTime.now().subtract(const Duration(hours: 1)),
          route: AppRoutes.partyLedgerDetail,
          referenceId: debtor.id,
        ),
      );
    } else if (advanceCust != null) {
      _notifications.add(
        NotificationModel(
          id: 'seed_advance_${advanceCust.id}',
          title: 'Credit Advance: ${advanceCust.name}',
          message: 'Customer has advance credit balance of PKR ${advanceCust.balance.abs().toStringAsFixed(0)}.',
          type: NotificationType.paymentDue,
          timestamp: DateTime.now().subtract(const Duration(hours: 1)),
          route: AppRoutes.partyLedgerDetail,
          referenceId: advanceCust.id,
        ),
      );
    } else {
      _notifications.add(
        NotificationModel(
          id: 'seed_khata_guide',
          title: 'Udhaar Register Active',
          message: 'Customer & Supplier Ledgers ready. Send automated WhatsApp bills and payment reminders.',
          type: NotificationType.paymentDue,
          timestamp: DateTime.now().subtract(const Duration(hours: 2)),
          route: AppRoutes.khataDirectory,
        ),
      );
    }

    // 4. Sales Closing / POS alert
    _notifications.add(
      NotificationModel(
        id: 'seed_sales_pos',
        title: 'Daily Sales & Profit Closing',
        message: 'POS Counter is open. Tap to view today\'s revenue, gross margins, and settlement split.',
        type: NotificationType.saleSummary,
        timestamp: DateTime.now().subtract(const Duration(hours: 3)),
        route: AppRoutes.reports,
      ),
    );

    // 5. Cloud Backup Reminder
    _notifications.add(
      NotificationModel(
        id: 'seed_cloud_backup',
        title: 'Google Drive Cloud Backup',
        message: 'Protect your ledger data against device loss with 1-tap Google Drive cloud backup.',
        type: NotificationType.cloudBackup,
        timestamp: DateTime.now().subtract(const Duration(hours: 4)),
        route: AppRoutes.settings,
        referenceId: 'backup_due',
      ),
    );
  }

  void simulateTestAlert({NotificationType? type}) {
    final t = type ?? NotificationType.stockAlert;
    final shopName = ShopState.instance.activeShop.name;
    switch (t) {
      case NotificationType.stockAlert:
        addNotification(
          title: 'Stock Warning: Fresh Milk Pack',
          message: 'Only 2 units remaining in $shopName inventory. Reorder soon.',
          type: NotificationType.stockAlert,
          route: AppRoutes.inventoryList,
        );
        break;
      case NotificationType.paymentDue:
        addNotification(
          title: 'Payment Reminder: Muhammad Tariq',
          message: 'Pending balance PKR 3,500 due for settlement.',
          type: NotificationType.paymentDue,
          route: AppRoutes.khataDirectory,
        );
        break;
      case NotificationType.creditLimitBreach:
        addNotification(
          title: 'Credit Limit Exceeded: Ali Khan',
          message: 'Current balance PKR 15,200 exceeds approved limit PKR 10,000.',
          type: NotificationType.creditLimitBreach,
          route: AppRoutes.khataDirectory,
        );
        break;
      case NotificationType.saleSummary:
        addNotification(
          title: 'POS Sale Completed: Bill #SK-520',
          message: 'Gross amount PKR 1,450 settled via Cash. 3 items billed.',
          type: NotificationType.saleSummary,
          route: AppRoutes.reports,
        );
        break;
      case NotificationType.cloudBackup:
        addNotification(
          title: 'Cloud Backup Successful',
          message: 'All shop ledger accounts safely encrypted and backed up to Google Drive.',
          type: NotificationType.cloudBackup,
          route: AppRoutes.settings,
        );
        break;
      case NotificationType.security:
        addNotification(
          title: 'Security: Register Locked',
          message: 'Terminal app PIN verification is currently active.',
          type: NotificationType.security,
          route: AppRoutes.settings,
        );
        break;
      case NotificationType.supplierPayable:
        addNotification(
          title: 'Supplier Payable Due: Al-Madina Traders',
          message: 'PKR 18,500 payable to supplier. Tap to review or settle.',
          type: NotificationType.supplierPayable,
          route: AppRoutes.khataDirectory,
        );
        break;
      case NotificationType.highValueMilestone:
        addNotification(
          title: 'Daily Sales Milestone Reached!',
          message: 'Today\'s revenue crossed PKR 25,000 across 14 completed orders.',
          type: NotificationType.highValueMilestone,
          route: AppRoutes.reports,
        );
        break;
      case NotificationType.deadStock:
        addNotification(
          title: 'Slow-Moving Stock: Cooking Oil 5L',
          message: '12 units in stock with 0 sales in the last 30 days. Consider a discount.',
          type: NotificationType.deadStock,
          route: AppRoutes.inventoryList,
        );
        break;
    }
  }

  void notifyCreditLimitBreach(PartyModel party) {
    final exists = _notifications.any(
      (n) => n.type == NotificationType.creditLimitBreach && n.referenceId == party.id && !n.isRead,
    );
    if (!exists) {
      final notif = NotificationModel(
        id: 'notif_limit_${party.id}_${DateTime.now().millisecondsSinceEpoch}',
        title: 'Credit Limit Exceeded: ${party.name}',
        message:
            'Warning: ${party.name}\'s credit balance (PKR ${party.balance.toStringAsFixed(0)}) has exceeded their approved limit (PKR ${party.creditLimit?.toStringAsFixed(0) ?? "0"})!',
        type: NotificationType.creditLimitBreach,
        timestamp: DateTime.now(),
        route: AppRoutes.partyLedgerDetail,
        referenceId: party.id,
      );
      _notifications.insert(0, notif);
      notifyListeners();
      LocalDatabaseService.instance.persistToDisk();
      _showSystemNotification(
        title: notif.title,
        body: notif.message,
        payload: notif.route,
      );
    }
  }

  void addNotification({
    required String title,
    required String message,
    required NotificationType type,
    String? route,
    String? referenceId,
  }) {
    _notifications.insert(
      0,
      NotificationModel(
        id: 'notif_${DateTime.now().millisecondsSinceEpoch}',
        title: title,
        message: message,
        type: type,
        timestamp: DateTime.now(),
        route: route,
        referenceId: referenceId,
      ),
    );
    notifyListeners();
    LocalDatabaseService.instance.persistToDisk();
    _showSystemNotification(
      title: title,
      body: message,
      payload: route,
    );
  }

  void markAsRead(String id) {
    final idx = _notifications.indexWhere((n) => n.id == id);
    if (idx != -1 && !_notifications[idx].isRead) {
      _notifications[idx].isRead = true;
      notifyListeners();
      LocalDatabaseService.instance.persistToDisk();
    }
  }

  void markAllAsRead() {
    for (final n in _notifications) {
      n.isRead = true;
    }
    notifyListeners();
    LocalDatabaseService.instance.persistToDisk();
  }

  void removeNotification(String id) {
    _notifications.removeWhere((n) => n.id == id);
    notifyListeners();
    LocalDatabaseService.instance.persistToDisk();
  }

  void clearAll() {
    _notifications.clear();
    notifyListeners();
    LocalDatabaseService.instance.persistToDisk();
  }

  void toggleSystemPermission(bool granted) {
    _hasSystemPermission = granted;
    notifyListeners();
  }

  // Database serialization
  List<Map<String, dynamic>> toDatabaseList() {
    return _notifications.map((n) => n.toMap()).toList();
  }

  void loadFromDatabase(List<dynamic> list) {
    _notifications.clear();
    for (final item in list) {
      if (item is Map) {
        _notifications.add(NotificationModel.fromMap(Map<String, dynamic>.from(item)));
      }
    }
    if (_notifications.isEmpty) {
      refreshContextualNotifications();
    }
    notifyListeners();
  }
}

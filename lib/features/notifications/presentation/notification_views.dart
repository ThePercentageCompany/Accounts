part of 'notification_center.dart';

/// Inbox filters: server filter, chip label, empty-state title and hint.
const _filters = [
  ('all', 'All', 'No notifications yet',
      'Task updates, deadlines and payroll alerts will appear here.'),
  ('unread', 'Unread', 'You’re all caught up', 'No unread notifications.'),
  ('task', 'Tasks', 'No task notifications',
      'Assignments, status changes and comments will appear here.'),
  ('payroll', 'Payroll', 'No payroll notifications',
      'Salary payments and payroll reminders will appear here.'),
  ('deadline', 'Deadlines', 'No deadline reminders',
      'Reminders about upcoming due dates will appear here.'),
  ('overdue', 'Overdue', 'Nothing overdue', 'Overdue task alerts will appear here.'),
];

const _soundLabels = {
  'chime': 'Chime',
  'bell': 'Bell',
  'alert': 'Alert',
  'none': 'Silent',
};

extension _NotificationViews on NotificationCenterState {
  // ---------------------------------------------------------------- inbox --

  Future<void> _open({bool refresh = true}) async {
    if (_sheetOpen || !mounted) return;
    _sheetOpen = true;
    if (refresh) unawaited(_load(force: true));
    if (_filter != 'all') unawaited(_loadFilter());
    try {
      final wide = MediaQuery.sizeOf(context).width >= 900;
      final bool? settings;
      if (wide) {
        settings = await showGeneralDialog<bool>(
          context: context,
          barrierDismissible: true,
          barrierLabel: 'Close notifications',
          barrierColor: Colors.black26,
          transitionDuration: const Duration(milliseconds: 220),
          pageBuilder: (context, _, _) => Align(
            alignment: Alignment.centerRight,
            child: Material(
              elevation: 12,
              color: Theme.of(context).colorScheme.surface,
              shape: const RoundedRectangleBorder(
                  borderRadius:
                      BorderRadius.horizontal(left: Radius.circular(20))),
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: 440,
                height: double.infinity,
                child: SafeArea(child: _inbox(context, panel: true)),
              ),
            ),
          ),
          transitionBuilder: (context, animation, _, child) => SlideTransition(
            position: Tween(begin: const Offset(1, 0), end: Offset.zero)
                .animate(CurvedAnimation(
                    parent: animation, curve: Curves.easeOutCubic)),
            child: child,
          ),
        );
      } else {
        settings = await showModalBottomSheet<bool>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          showDragHandle: true,
          constraints: const BoxConstraints(maxWidth: 680),
          builder: (context) => SizedBox(
            height: MediaQuery.sizeOf(context).height * .9,
            child: _inbox(context, panel: false),
          ),
        );
      }
      if (settings == true && mounted) await openSettings();
    } finally {
      _sheetOpen = false;
    }
  }

  Widget _inbox(BuildContext context, {required bool panel}) =>
      ValueListenableBuilder<int>(
        valueListenable: _changes,
        builder: (context, _, _) {
          final theme = Theme.of(context);
          final scheme = theme.colorScheme;
          final items = _visible;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(20, panel ? 16 : 0, 8, 8),
                child: Row(children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Notifications',
                            style: theme.textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w700)),
                        Text(
                          _unread == 0
                              ? 'You’re all caught up'
                              : '$_unread unread',
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (_unread > 0)
                    TextButton.icon(
                      onPressed: () => _read('all', true),
                      icon: const Icon(Icons.done_all, size: 18),
                      label: const Text('Mark all read'),
                    ),
                  IconButton(
                    tooltip: 'Notification settings',
                    onPressed: () => Navigator.pop(context, true),
                    icon: const Icon(Icons.tune),
                  ),
                  IconButton(
                    tooltip: 'Close notifications',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ]),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    for (final f in _filters)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          showCheckmark: false,
                          label: Text(f.$1 == 'unread' && _unread > 0
                              ? '${f.$2} · $_unread'
                              : f.$2),
                          selected: _filter == f.$1,
                          onSelected: (_) => _setFilter(f.$1),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 2,
                child: _visibleBusy && items.isNotEmpty
                    ? const LinearProgressIndicator()
                    : null,
              ),
              Expanded(
                child: RefreshIndicator(
                  onRefresh: () =>
                      _filter == 'all' ? _load(force: true) : _loadFilter(),
                  child: _inboxBody(context, items),
                ),
              ),
            ],
          );
        },
      );

  Widget _inboxBody(BuildContext context, List<Map<String, dynamic>> items) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final error = _filter == 'all' ? _error : _filterError;
    if (items.isEmpty) {
      final filter = _filters.firstWhere((f) => f.$1 == _filter);
      final Widget message;
      if (_visibleBusy) {
        message = const AppActivityIndicator();
      } else if (error != null) {
        message = Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.cloud_off_outlined, size: 40, color: scheme.error),
          const SizedBox(height: 12),
          Text(error, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton.tonalIcon(
            onPressed: () =>
                _filter == 'all' ? _load(force: true) : _loadFilter(),
            icon: const Icon(Icons.refresh),
            label: const Text('Retry'),
          ),
        ]);
      } else {
        message = Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
                color: scheme.primaryContainer.withAlpha(120),
                shape: BoxShape.circle),
            child: Icon(
                _filter == 'unread'
                    ? Icons.mark_email_read_outlined
                    : Icons.notifications_none,
                size: 34,
                color: scheme.primary),
          ),
          const SizedBox(height: 16),
          Text(filter.$3, style: theme.textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(filter.$4,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: scheme.onSurfaceVariant)),
        ]);
      }
      return LayoutBuilder(
        builder: (context, box) => ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            SizedBox(
              height: box.maxHeight,
              child: Center(
                  child: Padding(
                      padding: const EdgeInsets.all(24), child: message)),
            ),
          ],
        ),
      );
    }

    // Day headers in the company time zone, newest first.
    final now = businessTimestamp(
        DateTime.now().millisecondsSinceEpoch, widget.timeZone);
    final today = DateTime(now.year, now.month, now.day);
    String dayLabel(DateTime when) {
      final day = DateTime(when.year, when.month, when.day);
      final age = today.difference(day).inDays;
      if (age <= 0) return 'Today';
      if (age == 1) return 'Yesterday';
      if (age < 7) return DateFormat.EEEE().format(when);
      return DateFormat.yMMMMd().format(when);
    }

    final rows = <Object>[];
    String? lastLabel;
    for (final item in items) {
      final when = businessTimestamp(
          (item['createdAt'] as num).toInt(), widget.timeZone);
      final label = dayLabel(when);
      if (label != lastLabel) rows.add(label);
      lastLabel = label;
      rows.add(item);
    }
    final hasMore = _visibleHasMore;
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (hasMore && !_visibleBusy && n.metrics.extentAfter < 400) {
          _filter == 'all' ? _load(more: true) : _loadFilter(more: true);
        }
        return false;
      },
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
        itemCount: rows.length + (hasMore || error != null ? 1 : 0),
        itemBuilder: (context, index) {
          if (index == rows.length) {
            return Padding(
              padding: const EdgeInsets.all(12),
              child: Center(
                child: error != null
                    ? TextButton.icon(
                        onPressed: () => _filter == 'all'
                            ? _load(more: true)
                            : _loadFilter(more: true),
                        icon: const Icon(Icons.refresh),
                        label: Text(error))
                    : _visibleBusy
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : TextButton(
                            onPressed: () => _filter == 'all'
                                ? _load(more: true)
                                : _loadFilter(more: true),
                            child: const Text('Load older')),
              ),
            );
          }
          final row = rows[index];
          if (row is String) {
            return Padding(
              padding: EdgeInsets.fromLTRB(8, index == 0 ? 8 : 18, 8, 6),
              child: Text(row.toUpperCase(),
                  style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .8)),
            );
          }
          return Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: _tile(context, row as Map<String, dynamic>, now),
          );
        },
      ),
    );
  }

  (IconData, Color) _typeStyle(String? type, ThemeData theme) {
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final amber = dark ? AppTheme.zohoAmber : AppTheme.zohoAmberDark;
    final green = dark ? AppTheme.zohoGreen : AppTheme.zohoGreenDark;
    return switch (type) {
      'task-overdue' => (Icons.error_outline, scheme.error),
      'task-due' || 'task-deadline' => (Icons.alarm, amber),
      'payroll-paid' => (Icons.payments_outlined, green),
      'payroll-due' => (Icons.event_note_outlined, amber),
      'task-assigned' => (Icons.assignment_ind_outlined, scheme.primary),
      'task-unassigned' => (Icons.assignment_return_outlined, scheme.outline),
      'task-deleted' => (Icons.delete_outline, scheme.outline),
      'task-comment' => (Icons.chat_bubble_outline, scheme.primary),
      'task-attachment' => (Icons.attach_file, scheme.primary),
      'task-status' => (Icons.published_with_changes, scheme.primary),
      'push-test' => (Icons.notifications_active_outlined, scheme.outline),
      _ => (Icons.task_alt, scheme.primary),
    };
  }

  Widget _tile(BuildContext context, Map<String, dynamic> item, DateTime now) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final unread = item['readAt'] == null;
    final id = item['id'] as String;
    final task = item['taskId'];
    final canOpenTask = task is String &&
        task.isNotEmpty &&
        (item['metadata'] as Map?)?['canOpenTask'] != false;
    final created =
        businessTimestamp((item['createdAt'] as num).toInt(), widget.timeZone);
    final minutes = now.difference(created).inMinutes;
    final time = minutes < 1
        ? 'Just now'
        : minutes < 60
            ? '${minutes}m ago'
            : DateFormat.jm().format(created);
    final (icon, color) = _typeStyle(item['type'] as String?, theme);
    final body = '${item['body'] ?? ''}'.trim();
    final readLabel = unread ? 'Mark read' : 'Mark unread';

    Widget swipe(Alignment alignment) => Container(
          alignment: alignment,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          decoration: BoxDecoration(
              color: scheme.secondaryContainer,
              borderRadius: BorderRadius.circular(14)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(
                unread
                    ? Icons.mark_email_read_outlined
                    : Icons.mark_email_unread_outlined,
                color: scheme.onSecondaryContainer),
            const SizedBox(width: 8),
            Text(readLabel,
                style: TextStyle(color: scheme.onSecondaryContainer)),
          ]),
        );

    return Dismissible(
      key: ValueKey('notification-$id-$unread'),
      background: swipe(Alignment.centerLeft),
      secondaryBackground: swipe(Alignment.centerRight),
      confirmDismiss: (_) async {
        unawaited(_read(id, unread));
        return false;
      },
      child: Material(
        color: unread ? scheme.primary.withAlpha(16) : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () {
            if (unread) unawaited(_read(id, true));
            if (canOpenTask) {
              Navigator.pop(context);
              widget.onTask(task);
            }
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 4, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                      color: color.withAlpha(30), shape: BoxShape.circle),
                  child: Icon(icon, size: 20, color: color),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Text('${item['title']}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: unread
                                        ? FontWeight.w700
                                        : FontWeight.w500)),
                          ),
                          const SizedBox(width: 8),
                          Text(time,
                              style: theme.textTheme.bodySmall?.copyWith(
                                  color: unread
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant)),
                        ],
                      ),
                      if (body.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(body,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium
                                  ?.copyWith(color: scheme.onSurfaceVariant)),
                        ),
                      if (canOpenTask)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Row(children: [
                            Icon(Icons.arrow_forward,
                                size: 14, color: scheme.primary),
                            const SizedBox(width: 4),
                            Text('Open task',
                                style: theme.textTheme.labelMedium
                                    ?.copyWith(color: scheme.primary)),
                          ]),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: readLabel,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _read(id, unread),
                  icon: unread
                      ? Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                              color: scheme.primary, shape: BoxShape.circle))
                      : Icon(Icons.mark_email_unread_outlined,
                          size: 18, color: scheme.outline),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------- settings --

  Widget _section(BuildContext context, String title, IconData icon,
      List<Widget> children,
      {String? hint}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(icon, size: 18, color: scheme.primary),
            const SizedBox(width: 8),
            Text(title,
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w700)),
          ]),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 26),
              child: Text(hint,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant)),
            ),
          const SizedBox(height: 8),
          Card(
            elevation: 0,
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
                side: BorderSide(color: scheme.outlineVariant),
                borderRadius: BorderRadius.circular(14)),
            child: Column(children: children),
          ),
        ],
      ),
    );
  }

  String _timeText(BuildContext context, String value) {
    final parts = value.split(':');
    if (parts.length != 2) return value;
    return TimeOfDay(hour: int.parse(parts[0]), minute: int.parse(parts[1]))
        .format(context);
  }

  Future<String?> _pickTime(BuildContext context, String current) async {
    final parts = current.split(':');
    final picked = await showTimePicker(
      context: context,
      initialTime: parts.length == 2
          ? TimeOfDay(hour: int.parse(parts[0]), minute: int.parse(parts[1]))
          : const TimeOfDay(hour: 9, minute: 0),
    );
    if (picked == null) return null;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(picked.hour)}:${two(picked.minute)}';
  }

  Widget _settingsView(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final prefs = _prefs;
    final company = _soundSettings;
    final zone = '${_configuration['timeZone'] ?? widget.timeZone}';
    final quiet = '${prefs['quietStart'] ?? ''}'.isNotEmpty;
    final pushOn = _registeredToken != null;

    final deviceStatus = pushOn
        ? 'On for this device'
        : _pushAvailable
            ? 'Off on this device'
            : _busy && _configuration.isEmpty
                ? 'Checking availability…'
                : _error ??
                    (_configuration.isEmpty
                        ? 'Refresh to check push availability.'
                        : !_webPushSupported && nativePushPlatform == null
                            ? 'Push is unavailable here. On iPhone or iPad, add the website to your Home Screen and open it from there.'
                            : 'Push is unavailable. Check the workspace push configuration.');

    Widget toggle(String key, String title, String subtitle, IconData icon) =>
        SwitchListTile(
          secondary: Icon(icon),
          title: Text(title),
          subtitle: Text(subtitle),
          value: prefs[key] != false,
          onChanged: _savingPrefs ? null : (v) => _savePrefs({key: v}),
        );

    return SingleChildScrollView(
      padding: AppSpacing.page(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Notification settings', style: theme.textTheme.headlineSmall),
          const SizedBox(height: 4),
          Text('Choose what reaches you and how.',
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: scheme.onSurfaceVariant)),
          if (_settingsFeedback != null)
            Container(
              margin: const EdgeInsets.only(top: 16),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(12)),
              child: Semantics(
                liveRegion: true,
                child: Text(_settingsFeedback!,
                    style: TextStyle(color: scheme.onErrorContainer)),
              ),
            ),
          _section(context, 'This device', Icons.devices_outlined, [
            ListTile(
              leading: Icon(pushOn
                  ? Icons.notifications_active
                  : Icons.notifications_off_outlined),
              title: const Text('Push notifications'),
              subtitle: Text(deviceStatus),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: pushOn
                    ? FilledButton.tonalIcon(
                        onPressed: _testing || _pushBusy ? null : _testPush,
                        icon: const Icon(Icons.send_outlined),
                        label: Text(_testing
                            ? 'Queuing test…'
                            : 'Send test notification'),
                      )
                    : _pushAvailable
                        ? FilledButton.icon(
                            onPressed: _pushBusy
                                ? null
                                : () => _registerPush(requestPermission: true),
                            icon: const Icon(Icons.notifications_active_outlined),
                            label: Text(_pushBusy
                                ? 'Checking device…'
                                : 'Enable push notifications'),
                          )
                        : TextButton.icon(
                            onPressed: _busy ? null : () => _load(force: true),
                            icon: const Icon(Icons.refresh),
                            label: const Text('Refresh availability'),
                          ),
              ),
            ),
            if (_pushFeedback != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Semantics(
                    liveRegion: true,
                    child: Text(_pushFeedback!,
                        style: theme.textTheme.bodySmall)),
              ),
          ]),
          _section(context, 'Notify me about', Icons.checklist_outlined, [
            toggle('assignmentEnabled', 'Task assignments',
                'When a task is given to you or taken off you.',
                Icons.assignment_ind_outlined),
            toggle('updatesEnabled', 'Task updates',
                'Status changes, comments and attachments on your tasks.',
                Icons.chat_bubble_outline),
            toggle('deadlineEnabled', 'Deadline reminders',
                'Reminders before a task is due.', Icons.alarm),
            toggle('overdueEnabled', 'Overdue tasks',
                'When one of your tasks passes its due time.',
                Icons.error_outline),
          ], hint: 'Payroll alerts are always delivered.'),
          _section(context, 'Push delivery', Icons.phonelink_ring_outlined, [
            toggle('pushEnabled', 'Send to my phone and browser',
                'Off keeps alerts in this inbox only.',
                Icons.send_to_mobile_outlined),
            SwitchListTile(
              secondary: const Icon(Icons.bedtime_outlined),
              title: const Text('Quiet hours'),
              subtitle: Text(quiet
                  ? '${_timeText(context, '${prefs['quietStart']}')} – ${_timeText(context, '${prefs['quietEnd']}')}. Push alerts wait until the end.'
                  : 'Pause push alerts overnight.'),
              value: quiet,
              onChanged: _savingPrefs
                  ? null
                  : (on) => _savePrefs(on
                      ? {'quietStart': '22:00', 'quietEnd': '07:00'}
                      : {'quietStart': '', 'quietEnd': ''}),
            ),
            if (quiet) ...[
              for (final (key, label) in const [
                ('quietStart', 'From'),
                ('quietEnd', 'Until'),
              ])
                ListTile(
                  contentPadding: const EdgeInsets.only(left: 72, right: 16),
                  title: Text(label),
                  trailing: Text(_timeText(context, '${prefs[key]}'),
                      style: theme.textTheme.titleSmall
                          ?.copyWith(color: scheme.primary)),
                  onTap: _savingPrefs
                      ? null
                      : () async {
                          final value =
                              await _pickTime(context, '${prefs[key]}');
                          if (value != null) unawaited(_savePrefs({key: value}));
                        },
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(72, 0, 16, 12),
                child: Text('Times are in the company time zone ($zone).',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant)),
              ),
            ],
          ]),
          _section(
            context,
            'Sound',
            Icons.volume_up_outlined,
            [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_canManage) ...[
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        for (final entry in _soundLabels.entries)
                          ChoiceChip(
                            label: Text(entry.value),
                            selected: _sound == entry.key,
                            onSelected: _savingSound
                                ? null
                                : (_) {
                                    unawaited(
                                        _saveCompany({'sound': entry.key}));
                                    if (kIsWeb && entry.key != 'none') {
                                      unawaited(_pwa.enableSound().then((_) =>
                                          _pwa.playSound(
                                              entry.key, _volume, 'preview')));
                                    }
                                  },
                          ),
                      ]),
                      if (_sound != 'none')
                        Row(children: [
                          const Icon(Icons.volume_down_outlined),
                          Expanded(
                            child: Slider(
                              value: _volume.clamp(0.0, 1.0),
                              divisions: 10,
                              label: '${(_volume * 100).round()}%',
                              onChanged: _savingSound
                                  ? null
                                  : (v) {
                                      _configuration = {
                                        ..._configuration,
                                        'settings': {
                                          ..._soundSettings,
                                          'volume': v
                                        },
                                      };
                                      _notify();
                                    },
                              onChangeEnd: (v) =>
                                  unawaited(_saveCompany({'volume': v})),
                            ),
                          ),
                          const Icon(Icons.volume_up_outlined),
                        ]),
                    ] else
                      Text(
                          'Your company admin chose: ${_soundLabels[_sound] ?? 'Chime'}.'),
                    if (kIsWeb && _sound != 'none')
                      TextButton.icon(
                        onPressed: () => unawaited(_pwa.enableSound().then(
                            (_) => _pwa.playSound(_sound, _volume, 'preview'))),
                        icon: const Icon(Icons.play_arrow_outlined),
                        label: const Text('Play sound'),
                      ),
                  ],
                ),
              ),
            ],
            hint: _canManage
                ? 'Plays for everyone in this company when a notification arrives.'
                : 'Plays when a notification arrives while the app is open.',
          ),
          if (_canManage)
            _section(
              context,
              'Company reminders',
              Icons.schedule_outlined,
              [
                ListTile(
                  leading: const Icon(Icons.wb_sunny_outlined),
                  title: const Text('Daily reminder time'),
                  subtitle: const Text('When daily task reminders are sent.'),
                  trailing: Text(
                      _timeText(context,
                          '${company['dailyReminderTime'] ?? '09:00'}'),
                      style: theme.textTheme.titleSmall
                          ?.copyWith(color: scheme.primary)),
                  onTap: _savingSound
                      ? null
                      : () async {
                          final value = await _pickTime(context,
                              '${company['dailyReminderTime'] ?? '09:00'}');
                          if (value != null) {
                            unawaited(
                                _saveCompany({'dailyReminderTime': value}));
                          }
                        },
                ),
                ListTile(
                  leading: const Icon(Icons.hourglass_bottom),
                  title: const Text('Default due time'),
                  subtitle: const Text(
                      'Tasks without an end time are due at this time on their due date.'),
                  trailing: Text(
                      _timeText(
                          context, '${company['deadlineCutoff'] ?? '23:59'}'),
                      style: theme.textTheme.titleSmall
                          ?.copyWith(color: scheme.primary)),
                  onTap: _savingSound
                      ? null
                      : () async {
                          final value = await _pickTime(context,
                              '${company['deadlineCutoff'] ?? '23:59'}');
                          if (value != null) {
                            unawaited(_saveCompany({'deadlineCutoff': value}));
                          }
                        },
                ),
              ],
              hint: 'Admins only. Applies to everyone, in $zone time.',
            ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

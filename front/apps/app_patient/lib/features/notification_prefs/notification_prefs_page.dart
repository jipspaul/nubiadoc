import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:get_it/get_it.dart';
import 'package:nubia_design_system/nubia_design_system.dart';
import 'package:nubia_domain/nubia_domain.dart';

import '../../router/back_or_home_leading.dart';
import 'notification_prefs_cubit.dart';

class NotificationPrefsPage extends StatelessWidget {
  const NotificationPrefsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocProvider(
      create: (_) => GetIt.instance<NotificationPrefsCubit>()..load(),
      child: Scaffold(
        appBar: AppBar(
          leading: backOrHomeLeading(context),
          title: const Text('Préférences notifications'),
        ),
        body: const _PrefsBody(),
      ),
    );
  }
}

class _PrefsBody extends StatelessWidget {
  const _PrefsBody();

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<NotificationPrefsCubit, NotificationPrefsState>(
      listenWhen: (_, s) => s is NotificationPrefsError,
      listener: (context, state) {
        if (state is NotificationPrefsError) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.message)),
          );
        }
      },
      builder: (context, state) {
        if (state is NotificationPrefsLoading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (state is NotificationPrefsError) {
          return NubiaErrorWidget(
            message: state.message,
            onRetry: () => context.read<NotificationPrefsCubit>().load(),
          );
        }
        if (state is NotificationPrefsLoaded) {
          final legacy = state.legacyPrefs;
          final p = state.prefs;
          final cubit = context.read<NotificationPrefsCubit>();
          final locked = state.saving;
          return ListView(
            key: const Key('notif_prefs_list'),
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            children: [
              _NotifBlock(
                blockKey: const Key('notif_block_channels'),
                icon: Icons.notifications_active,
                title: 'Comment vous prévenir',
                rows: [
                  _ChannelButtonsRow(
                    prefs: legacy,
                    locked: locked,
                    onChanged: cubit.saveLegacy,
                  ),
                ],
              ),
              const SizedBox(height: 16),
              NubiaCard(
                key: const Key('notif_block_quiet_hours'),
                child: _PrefRow(
                  rowKey: const Key('notif_quiet_hours'),
                  icon: Icons.bedtime,
                  title: 'Pas avant 8h ni après 21h',
                  subtitle: 'Sauf urgence de votre cabinet',
                  value: legacy.quietHours,
                  locked: locked,
                  onChanged: (v) =>
                      cubit.saveLegacy(legacy.copyWith(quietHours: v)),
                ),
              ),
              const SizedBox(height: 16),
              _NotifBlock(
                blockKey: const Key('notif_block_appointments'),
                icon: Icons.event,
                title: 'Rendez-vous',
                rows: [
                  _LockedPrefRow(
                    rowKey: const Key('notif_appointments'),
                    badgeKey: const Key('notif_appointments_locked_badge'),
                    title: 'Confirmation et modification',
                    subtitle: "Quand un RDV est créé, déplacé ou annulé",
                  ),
                  _PendingApiPrefRow(
                    rowKey: const Key('notif_appointments_reminder_48h'),
                    title: 'Rappel 48 h avant',
                  ),
                  _PendingApiPrefRow(
                    rowKey: const Key('notif_appointments_reminder_2h'),
                    title: 'Rappel 2 h avant',
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _NotifBlock(
                blockKey: const Key('notif_block_care'),
                icon: Icons.medical_services,
                title: 'Mes soins',
                rows: [
                  _PrefRow(
                    rowKey: const Key('notif_messages'),
                    title: 'Messages du cabinet',
                    subtitle: 'Réponses de votre praticien ou du secrétariat',
                    value: p.inappMessagerie,
                    locked: locked,
                    onChanged: (v) => cubit.save(p.copyWith(
                      inappMessagerie: v,
                      pushMessagerie: v,
                      emailMessagerie: v,
                    )),
                  ),
                  // #8890 : catégorie réelle `labo` (comptes-rendus/travaux
                  // de labo renvoyés) — aucun kind `document_*` n'existe,
                  // `lab_work_returned` est ce qui s'en approche le plus.
                  _PrefRow(
                    rowKey: const Key('notif_documents'),
                    title: 'Nouveaux documents',
                    subtitle: 'Ordonnances, comptes-rendus, factures',
                    value: p.inappLabo,
                    locked: locked,
                    onChanged: (v) => cubit.save(p.copyWith(
                      inappLabo: v,
                      pushLabo: v,
                    )),
                  ),
                  // #8890 : `stock` est une porte réelle (`order_status_changed`,
                  // 17 notifications dans le repro) — n'était affiché qu'en
                  // "Toujours activé" faute de vocabulaire côté app patient.
                  _PrefRow(
                    rowKey: const Key('notif_pharmacy_order'),
                    title: 'Suivi de commande pharmacie',
                    subtitle: 'Préparation, commande prête à retirer',
                    value: p.inappStock,
                    locked: locked,
                    onChanged: (v) => cubit.save(p.copyWith(
                      inappStock: v,
                      pushStock: v,
                    )),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _NotifBlock(
                blockKey: const Key('notif_block_home_care'),
                icon: Icons.home_filled,
                title: 'Soins à domicile',
                rows: [
                  // #8890 : catégorie réelle `visites` (`visit_status_changed`,
                  // `visit_request_expired`, cf. #8887 pour le mapping côté porte).
                  _PrefRow(
                    rowKey: const Key('notif_home_care'),
                    title: 'Suivi de visite à domicile',
                    subtitle:
                        "Mise à jour d'une visite, disponibilité infirmière",
                    value: p.inappVisites,
                    locked: locked,
                    onChanged: (v) => cubit.save(p.copyWith(
                      inappVisites: v,
                      pushVisites: v,
                    )),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _NotifBlock(
                blockKey: const Key('notif_block_billing'),
                icon: Icons.payments,
                title: 'Devis et paiements',
                rows: [
                  // #8890 : catégorie réelle `devis` — `quote_received`,
                  // `quote_relance`, `pharmacy_quote_sent`. Les deux bascules
                  // de ce bloc commandent la même catégorie (aucune porte
                  // dédiée "paiement" n'existe ; `quote_relance` est la
                  // relance de paiement d'un devis).
                  _PrefRow(
                    rowKey: const Key('notif_quote'),
                    title: 'Nouveau devis à signer',
                    subtitle: 'Un devis vous a été envoyé ou vous attend',
                    value: p.inappDevis,
                    locked: locked,
                    onChanged: (v) => cubit.save(p.copyWith(
                      inappDevis: v,
                      pushDevis: v,
                      emailDevis: v,
                    )),
                  ),
                  _PrefRow(
                    rowKey: const Key('notif_payments'),
                    title: 'Rappel de paiement',
                    subtitle: 'Solde impayé au cabinet',
                    value: p.inappDevis,
                    locked: locked,
                    onChanged: (v) => cubit.save(p.copyWith(
                      inappDevis: v,
                      pushDevis: v,
                      emailDevis: v,
                    )),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _NotifBlock(
                blockKey: const Key('notif_block_practice'),
                icon: Icons.campaign,
                title: 'Le cabinet',
                rows: [
                  _PrefRow(
                    rowKey: const Key('notif_prevention'),
                    title: 'Actualités et prévention',
                    subtitle: 'Dépend de votre consentement marketing',
                    value: legacy.prevention,
                    locked: locked,
                    onChanged: (v) =>
                        cubit.saveLegacy(legacy.copyWith(prevention: v)),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _infoBanner(context),
            ],
          );
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _infoBanner(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Container(
      key: const Key('notif_prefs_info_banner'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.infoBg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield_outlined, size: 18, color: tokens.infoFg),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              "Les notifications de rendez-vous ne peuvent pas être "
              "désactivées : elles vous informent d'un changement qui "
              "vous concerne directement. Vous pouvez en revanche "
              'choisir par quel canal les recevoir.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: tokens.infoFg,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Bloc carte thématique (`.blk`) : en-tête icône + titre (`.bh`), puis les
/// lignes bascule (`.tgr`) séparées par des diviseurs.
class _NotifBlock extends StatelessWidget {
  const _NotifBlock({
    required this.blockKey,
    required this.icon,
    required this.title,
    required this.rows,
  });

  final Key blockKey;
  final IconData icon;
  final String title;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return NubiaCard(
      key: blockKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: cs.primary),
              const SizedBox(width: 8),
              Text(
                title,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          for (final (i, row) in rows.indexed) ...[
            if (i > 0) const Divider(height: 20),
            row,
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Sélecteur de canaux (`.chn`) : trois boutons côte à côte, un par canal.
class _ChannelButtonsRow extends StatelessWidget {
  const _ChannelButtonsRow({
    required this.prefs,
    required this.locked,
    required this.onChanged,
  });

  final NotificationPreferences prefs;
  final bool locked;
  final ValueChanged<NotificationPreferences> onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _ChannelButton(
            buttonKey: const Key('notif_push'),
            icon: Icons.smartphone,
            label: 'Notification',
            selected: prefs.pushEnabled,
            locked: locked,
            onTap: () =>
                onChanged(prefs.copyWith(pushEnabled: !prefs.pushEnabled)),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _ChannelButton(
            buttonKey: const Key('notif_email'),
            icon: Icons.mail,
            label: 'E-mail',
            selected: prefs.emailEnabled,
            locked: locked,
            onTap: () =>
                onChanged(prefs.copyWith(emailEnabled: !prefs.emailEnabled)),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _ChannelButton(
            buttonKey: const Key('notif_sms'),
            icon: Icons.sms,
            label: 'SMS',
            selected: prefs.smsEnabled,
            locked: locked,
            onTap: () =>
                onChanged(prefs.copyWith(smsEnabled: !prefs.smsEnabled)),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

/// Bouton-canal (`.cb`) : icône + libellé sur deux lignes, 56px, rayon 11.
/// Actif (`.cb.on`) = bordure/texte émeraude (`brand600`/`brand800`) sur fond
/// `brand50` ; inactif = bordure `n200`, texte `n600`.
class _ChannelButton extends StatelessWidget {
  const _ChannelButton({
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final Key buttonKey;
  final IconData icon;
  final String label;
  final bool selected;
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    final Color foreground =
        selected ? NubiaColors.brand800 : tokens.neutralFg;
    final BorderRadius radius = BorderRadius.circular(11);

    return Material(
      color: selected ? NubiaColors.brand50 : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        key: buttonKey,
        onTap: locked ? null : onTap,
        borderRadius: radius,
        child: Container(
          height: 56,
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(
              color: selected ? NubiaColors.brand600 : tokens.borderSubtle,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: foreground),
              const SizedBox(height: 4),
              Text(
                label,
                style: textTheme.labelSmall?.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Ligne bascule (`.tgr`) : titre (`.l1`) + sous-titre (`.l2`) + [NubiaToggle].
class _PrefRow extends StatelessWidget {
  const _PrefRow({
    required this.rowKey,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.locked,
    required this.onChanged,
    this.icon,
  });

  final Key rowKey;
  final IconData? icon;
  final String title;
  final String subtitle;
  final bool value;
  final bool locked;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 20, color: cs.primary),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: textTheme.bodyLarge),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          NubiaToggle(
            key: rowKey,
            value: value,
            onChanged: locked ? null : onChanged,
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Bascule verrouillée activée : la notification part déjà en production et
/// ne peut pas être désactivée (seul le canal de réception reste choisissable
/// pour les RDV ; pour les autres familles, aucun champ API dédié n'existe
/// encore pour couper l'envoi — cf. #8770).
class _LockedPrefRow extends StatelessWidget {
  const _LockedPrefRow({
    required this.rowKey,
    required this.title,
    required this.subtitle,
    this.badgeKey,
  });

  final Key rowKey;
  final Key? badgeKey;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(child: Text(title, style: textTheme.bodyLarge)),
                    const SizedBox(width: 8),
                    _PrefBadge(
                      badgeKey: badgeKey,
                      icon: Icons.lock,
                      label: 'Toujours activé',
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          NubiaToggle(key: rowKey, value: true, onChanged: null),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

/// Sous-bascule sans champ `NotificationPreferences` dédié, pour une
/// notification qui n'est **pas encore émise** en production (cf. #5314).
/// Réservée à ce cas : si la notification part déjà, le badge
/// « Bientôt disponible » mentirait à l'utilisateur — utiliser
/// [_LockedPrefRow] à la place (cf. #8770). Désactivée plutôt que mappée à
/// un champ parent, pour ne jamais persister un état que l'utilisateur n'a
/// pas explicitement choisi.
class _PendingApiPrefRow extends StatelessWidget {
  const _PendingApiPrefRow({
    required this.rowKey,
    required this.title,
  });

  final Key rowKey;
  final String title;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    final textTheme = Theme.of(context).textTheme;
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        style: textTheme.bodyLarge
                            ?.copyWith(color: tokens.textTertiary),
                      ),
                    ),
                    const SizedBox(width: 8),
                    const _PrefBadge(
                      icon: Icons.hourglass_empty,
                      label: 'Bientôt disponible',
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          NubiaToggle(key: rowKey, value: false, onChanged: null),
        ],
      ),
    );
  }
}

/// Étiquette compacte (icône + libellé) utilisée pour signaler l'état d'une
/// bascule : verrouillée (`Toujours activé`) ou en attente d'API
/// (`Bientôt disponible`).
class _PrefBadge extends StatelessWidget {
  const _PrefBadge({this.badgeKey, required this.icon, required this.label});

  final Key? badgeKey;
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<NubiaTokens>()!;
    return Container(
      key: badgeKey,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: tokens.borderSubtle,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: tokens.textTertiary),
          const SizedBox(width: 4),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: tokens.textTertiary,
                  fontWeight: FontWeight.w600,
                ),
          ),
        ],
      ),
    );
  }
}

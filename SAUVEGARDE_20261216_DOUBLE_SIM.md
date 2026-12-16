# SMSenvoie — alternance des SIM et priorité API, 16 décembre 2026

## Réglages

Web et Android 1.3.33+80 proposent la SIM automatique, une SIM fixe ou deux SIM en alternance. Le seuil par défaut en double SIM est de 10 messages, modifiable de 1 à 1 000 000. La première carte est au choix. L’aperçu est une estimation avant filtrage. Android vérifie les cartes actives. En double SIM il attend si une carte manque, sans facturer de tentative.

## API publique

POST /api/v1/sms accepte sim_slot (0 ou 1), sim_batch_size et, pour partager le compteur entre appels, sim_rotation_id. Indiquer device_id en double SIM. Le compteur est isolé par organisation, clé API, téléphone, identifiant de rotation, première SIM et seuil. Sans identifiant de rotation, une requête crée une série indépendante. Les options sont décrites dans /docs/api. Les appels sans ces options conservent le routage automatique.

## Ordonnancement

Le serveur ne réserve pas de messages au-delà du prochain changement de SIM. Seules les confirmations d’envoi font avancer le compteur, même si un SMS a plusieurs parties. Les rapports répétés, échecs, STOP et accusés de réception ne le font pas avancer. Le téléphone contrôle la priorité avant chaque envoi. Un SMS engagé se termine, puis les envois API admissibles passent avant les campagnes, même urgentes. La campagne reprend sur la bonne SIM après succès ou échec définitif des envois API. Une pause manuelle ou une annulation reste effective.

## Livraison

Utiliser exclusivement supabase/releases/sim-rotation-20261216.json puis publier le web et l’APK. Ne pas appliquer les migrations temp_. Le web et la nouvelle application nécessitent cette migration. Installer 1.3.33 sur le téléphone émetteur pour le sélecteur et la détection des deux cartes.

APK arm64 signée avec le même certificat que 1.3.32, versionCode 2080, SHA-256 a8147c867f3b68b0d29262ab396c72844bb82e462e757c70ed17e4a5545e5f37.
Tests locaux réussis avec PostgreSQL embarqué (18), web (29) et Flutter (74 hors ancien test de compteur de démonstration). Compilation Next.js et APK des trois architectures réussies. Les 21 erreurs TypeScript antérieures restent présentes. Aucun SMS réel envoyé. Le fonctionnement radio sur téléphone double SIM reste à valider avec autorisation.
